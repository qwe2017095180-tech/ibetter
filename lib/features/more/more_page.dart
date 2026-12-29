import 'package:flutter/foundation.dart' show defaultTargetPlatform, kIsWeb, TargetPlatform;
import 'package:flutter/services.dart' show Clipboard;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../app/app_brand.dart';
import '../../app/router.dart';
import '../../app/theme/app_colors.dart';
import '../../core/platform/native_bridge.dart';
import '../../core/widgets/common.dart';
import '../icon_picker/icon_registry.dart';
import '../qingsong/qingsong_client.dart';
import '../qingsong/qingsong_config.dart';
import '../qingsong/qingsong_providers.dart';
import '../qingsong/qingsong_relay_crypto.dart';
import '../reminders/notification_health_sheet.dart';
import '../reminders/notification_service.dart';
import '../updates/update_dialog.dart';
import '../updates/update_models.dart';
import '../updates/update_providers.dart';

/// "更多" tab: app info, GitHub Releases in-app update settings, and manual check.
class MorePage extends ConsumerStatefulWidget {
  const MorePage({super.key});

  @override
  ConsumerState<MorePage> createState() => _MorePageState();
}

class _MorePageState extends ConsumerState<MorePage> {
  bool _manual = false;
  bool _pairing = false;
  static const _options = {
    15: '15 分钟',
    30: '30 分钟',
    60: '1 小时',
    120: '2 小时',
    1440: '1 天',
    2880: '2 天',
    4320: '3 天',
    5760: '4 天',
    7200: '5 天',
    8640: '6 天',
    10080: '7 天',
  };

  Future<void> _requestNotifications() async {
    try {
      await ref.read(notificationServiceProvider).requestPermission();
      if (mounted) ref.invalidate(notificationHealthProvider);
    } catch (_) {
      // Keep pairing usable without OS notification support.
    }
  }

  Future<void> _pair({bool scan=false}) async {
    if (_pairing) return;
    setState(() => _pairing = true);
    try {
      String? raw;
      if (scan) {
        raw = await ref.read(nativeBridgeProvider).scanQrCode();
        if (raw == null) return;
      } else {
        try {
          raw = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
        } catch (_) {}
      }
      if (!mounted) return;
      var payload = parseQingsongPairingInput(raw ?? '');
      if(scan && payload==null){
        _showSnack('请扫描电脑端「连接轻松打卡」中的配对二维码');
        return;
      }
      if (payload == null) {
        raw = await _showTextPromptDialog(
          title: '粘贴配对口令',
          description: '从电脑端「连接轻松打卡」复制完整口令。请勿将口令分享给他人。',
          initialValue: '',
          hintText: 'qingsong://pair?...',
          fieldKey: const ValueKey('qingsong_pair_input'),
          private: true,
        );
        if (raw == null || !mounted) return;
        payload = parseQingsongPairingInput(raw);
      }
      if (payload == null) {
        _showSnack('口令无效，请重新复制完整的 v2 配对口令');
        return;
      }
      await ref.read(qingsongConfigProvider.notifier).pair(payload);
      if (!mounted) return;
      await _requestNotifications();
      if (!mounted) return;
      final sync = ref.read(qingsongSyncProvider.notifier);
      final result=await sync.sync();
      _showSnack(result.ok?result.message:'配对已保存，${result.message}');
    } finally {
      if (mounted) setState(() => _pairing = false);
    }
  }

  Future<void> _editRelay(QingsongConfig c, bool secret) async {
    final saved = await _showTextPromptDialog(
      title: secret ? '跨网密钥' : '中继服务器地址',
      description: secret ? '填写电脑提供的 32 位密钥，区分大小写。' : '请使用与电脑端相同的中继服务器；如遇 429 限流可切换备用线路。',
      initialValue: secret ? c.relaySecret : c.relayUrl,
      hintText: secret ? '32 位密钥' : 'https://ntfy.tedomum.fr',
      private: secret,
      clearLabel: secret ? '清除' : null,
      presets: secret
          ? const []
          : const [
              (label: 'ntfy.tedomum.fr（推荐）', value: 'https://ntfy.tedomum.fr'),
              (label: 'ntfy.envs.net（备用）', value: 'https://ntfy.envs.net'),
              (label: 'ntfy.sh（官方）', value: 'https://ntfy.sh'),
            ],
    );
    if (!mounted || saved == null) return;
    if (secret ? saved.isNotEmpty && !validRelaySecret(saved) : normalizeRelayUrl(saved) == null) {
      _showSnack(secret ? '密钥格式有误' : '中继服务器地址无效');
      return;
    }
    await ref
        .read(qingsongConfigProvider.notifier)
        .change(
          (old) => secret
              ? old.copyWith(relaySecret: saved)
              : old.copyWith(relayUrl: normalizeRelayUrl(saved)),
        );
    if (mounted && secret && saved.isNotEmpty) await _requestNotifications();
  }

  Future<void> _pickMinutes(QingsongConfig c) async {
    final selected = c.deadlineReminderMinutes.toSet();
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (context, update) => AlertDialog(
          title: const Text('截止前本地提醒'),
          scrollable: true,
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final option in _options.entries)
                CheckboxListTile(
                  title: Text(option.value),
                  value: selected.contains(option.key),
                  onChanged: (value) => update(() {
                    if (value == true) {
                      selected.add(option.key);
                    } else {
                      selected.remove(option.key);
                    }
                  }),
                ),
            ],
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
            FilledButton(
              onPressed: selected.isEmpty ? null : () => Navigator.pop(ctx, true),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    if (saved == true && mounted) {
      await ref
          .read(qingsongConfigProvider.notifier)
          .change(
            (old) => old.copyWith(
              deadlineReminderEnabled: true,
              deadlineReminderMinutes: selected.toList()..sort(),
            ),
          );
      if (mounted) await _requestNotifications();
    }
  }

  bool _checking = false;
  bool _testingQingsong = false;

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _checkUpdate() async {
    if (_checking) return;

    final service = ref.read(updateServiceProvider);
    final prefetch = ref.read(updatePrefetchProvider);
    if (prefetch.isReady && prefetch.release != null) {
      final preparedPath = await service.getPreparedApkPath(prefetch.release!);
      if (!mounted) return;
      if (preparedPath != null) {
        final currentVersion = prefetch.currentVersion ??
            (ref.read(currentAppVersionProvider).asData?.value ?? AppVersion.fallback);
        await showUpdateDialog(
          context,
          release: prefetch.release!,
          currentVersion: currentVersion,
          allowIgnore: false,
          preparedApkPath: preparedPath,
        );
        return;
      }
      ref.read(updatePrefetchProvider.notifier).clear();
    }

    setState(() => _checking = true);
    late final UpdateConfig config;
    late final UpdateCheckResult result;
    try {
      config = await ref.read(updateConfigProvider.future);
      result = await service.checkForUpdate(config);
    } finally {
      if (mounted) setState(() => _checking = false);
    }
    if (!mounted) return;

    switch (result.status) {
      case UpdateCheckStatus.updateAvailable:
        final release = result.release!;
        final preparedPath = await service.getPreparedApkPath(release);
        if (!mounted) return;
        if (preparedPath != null) {
          ref.read(updatePrefetchProvider.notifier).markReady(
                release: release,
                currentVersion: result.currentVersion,
                preparedApkPath: preparedPath,
              );
        }
        await showUpdateDialog(
          context,
          release: release,
          currentVersion: result.currentVersion,
          allowIgnore: false,
          preparedApkPath: preparedPath,
        );
      case UpdateCheckStatus.upToDate:
        await service.cleanupStaleApks();
        if (!mounted) return;
        ref.read(updatePrefetchProvider.notifier).clear();
        _showSnack(result.message ?? '当前已是最新版本');
      case UpdateCheckStatus.notConfigured:
        _showSnack(result.message ?? '请先配置 GitHub 仓库');
        await _editRepoDialog(config.repo);
      case UpdateCheckStatus.error:
        _showSnack(result.message ?? '检查更新失败');
    }
  }

  Future<void> _editRepoDialog(String initialRepo) async {
    final saved = await _showTextPromptDialog(
      title: '配置 GitHub 仓库',
      description: '填写托管 APK Release 的公开仓库名称，格式为 owner/repo：',
      initialValue: initialRepo,
      hintText: '例如：yourname/ibetter',
    );
    if (saved == null || !mounted) return;
    if (saved.isNotEmpty && !UpdateConfig.isValidRepo(saved)) {
      _showSnack('仓库格式应为 owner/repo');
      return;
    }
    await ref.read(updateConfigProvider.notifier).setRepo(saved);
    _showSnack(saved.isEmpty ? '已清除仓库配置' : '已保存仓库：$saved');
  }

  Future<void> _editMirrorDialog(String initialMirror) async {
    final saved = await _showTextPromptDialog(
      title: '下载加速前缀（默认开启镜像）',
      description: '默认已使用 gh-proxy.com 镜像源并支持自动切换/回退；也可点选下方常用线路或清空恢复直连 GitHub。',
      initialValue: initialMirror,
      hintText: '例如：https://gh-proxy.com/（留空为直连）',
      clearLabel: '切换为直连',
      presets: [
        for (final preset in UpdateConfig.mirrorPresets)
          (label: preset.label, value: preset.prefix),
      ],
    );
    if (saved == null || !mounted) return;
    await ref.read(updateConfigProvider.notifier).setMirrorPrefix(saved);
    _showSnack(saved.isEmpty ? '已恢复直连下载' : '已保存下载加速前缀');
  }

  Future<void> _editQingsongAddressDialog(String initialAddress) async {
    final saved = await _showTextPromptDialog(
      title: '电脑地址（轻松日程）',
      description: '在电脑浏览器打开轻松日程的「连接轻松打卡」页面，开启后把显示的局域网地址填在这里：',
      initialValue: initialAddress,
      hintText: '例如：192.168.1.8:7790',
      fieldKey: const ValueKey('qingsong_address_input'),
      clearLabel: initialAddress.isNotEmpty ? '清除' : null,
    );
    if (saved == null || !mounted) return;
    if (saved.isNotEmpty && normalizeQingsongAddress(saved) == null) {
      _showSnack('地址格式不对，请填写如 192.168.1.8:7790');
      return;
    }
    await ref.read(qingsongConfigProvider.notifier).setAddress(saved);
    _showSnack(saved.isEmpty ? '已清除电脑地址' : '已保存地址：$saved');
  }

  Future<void> _editQingsongTokenDialog(String initialToken) async {
    final saved = await _showTextPromptDialog(
      title: '配对码（轻松日程）',
      description: '填写电脑「连接轻松打卡」页面上显示的 8 位配对码（不区分大小写）：',
      initialValue: initialToken,
      hintText: '8 位配对码',
      fieldKey: const ValueKey('qingsong_token_input'),
      uppercase: true,
    );
    if (saved == null || !mounted) return;
    await ref.read(qingsongConfigProvider.notifier).setToken(saved);
    _showSnack(saved.isEmpty ? '已清除配对码' : '已保存配对码');
  }

  Future<String?> _showTextPromptDialog({
    required String title,
    required String description,
    required String initialValue,
    required String hintText,
    Key? fieldKey,
    String? clearLabel,
    bool uppercase = false,
    bool private = false,
    List<({String label, String value})> presets = const [],
  }) {
    return showDialog<String>(
      context: context,
      builder: (_) => _TextPromptDialog(
        title: title,
        description: description,
        initialValue: initialValue,
        hintText: hintText,
        fieldKey: fieldKey,
        clearLabel: clearLabel,
        uppercase: uppercase,
        private: private,
        presets: presets,
      ),
    );
  }

  Future<void> _testQingsongConnection() async {
    if (_testingQingsong) return;
    setState(() => _testingQingsong = true);
    try {
      final outcome = await ref.read(qingsongSyncProvider.notifier).testConnection();
      _showSnack(outcome.message);
    } finally {
      if (mounted) setState(() => _testingQingsong = false);
    }
  }

  Future<void> _syncQingsongNow() async {
    final outcome = await ref.read(qingsongSyncProvider.notifier).sync();
    _showSnack(outcome.message);
  }

  String _formatSyncSubtitle(QingsongConfig config, QingsongSyncState syncState) {
    if (syncState.syncing) return '正在与电脑同步…';
    if (syncState.lastError != null) return '上次失败：${syncState.lastError}';
    if (config.lastSyncAt == null) {
      return config.isConfigured ? '尚未同步，点击立即同步' : '请扫码或粘贴口令配对';
    }
    final d = DateTime.fromMillisecondsSinceEpoch(config.lastSyncAt!);
    final hh = d.hour.toString().padLeft(2, '0');
    final mm = d.minute.toString().padLeft(2, '0');
    final summary = syncState.lastSummary;
    final timeStr = '${d.month}月${d.day}日 $hh:$mm';
    return summary == null ? '上次同步：$timeStr' : '上次同步：$timeStr（$summary）';
  }

  void _showAttributionDialog() {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('开源许可说明'),
        content: const Text(
          '本应用内置习惯图标基于 Microsoft Fluent Emoji（MIT License, Copyright (c) Microsoft Corporation）制作。\n\n'
          '所有打卡记录与提醒数据均保存在本机 SQLite 数据库中。',
          style: TextStyle(fontSize: 14, height: 1.5),
        ),
        actions: [TextButton(onPressed: () => Navigator.of(ctx).pop(), child: const Text('知道了'))],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final version = ref.watch(currentAppVersionProvider).asData?.value ?? AppVersion.fallback;
    final config = ref.watch(updateConfigProvider).asData?.value ?? const UpdateConfig();
    final prefetch = ref.watch(updatePrefetchProvider);
    final qsConfig = ref.watch(qingsongConfigProvider).asData?.value ?? const QingsongConfig();
    final qsSync = ref.watch(qingsongSyncProvider);
    final settings = ref.read(qingsongConfigProvider.notifier);
    final android = !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
    final health = android ? ref.watch(notificationHealthProvider).asData?.value : null;
    const modes = {'auto': '自动', 'lan': '仅局域网', 'relay': '仅跨网'};
    Widget toggle(
      String title,
      bool value,
      QingsongConfig Function(QingsongConfig, bool) change, {
      String? subtitle,
      VoidCallback? onTap,
      bool permission = false,
      Key? key,
    }) {
      Future<void> save(bool next) async {
        await settings.change((c) => change(c, next));
        if (next && permission && mounted) await _requestNotifications();
      }

      return _MoreRow(
        key: key,
        icon: Icons.notifications_outlined,
        title: title,
        subtitle: subtitle,
        trailing: Switch(value: value, onChanged: save),
        onTap: onTap ?? () => save(!value),
      );
    }

    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: const AppTopBar(title: '更多'),
      body: ListView(
        padding: const EdgeInsets.only(top: 6, bottom: 28),
        children: [
          SectionCard(
            padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 18),
            child: Row(
              children: [
                const HabitIcon('achievement/trophy', size: 52),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      const Text(
                        '${AppBrand.name} · 人生养成计划',
                        style: TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          color: AppColors.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        '当前版本 ${version.fullLabel}',
                        style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text('轻松日程 · 连接与配对', style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
          SectionCard(
            child: Column(
              children: [

 Padding(padding:const EdgeInsets.fromLTRB(16,14,16,4),child:Column(
   crossAxisAlignment:CrossAxisAlignment.stretch,children:[
     Text(qsConfig.isConfigured?'已配对 · ${qsConfig.lastTransport.isEmpty?'等待同步':qsConfig.lastTransport}':'未配对 · 请打开电脑上的「连接轻松打卡」',
     style:const TextStyle(fontSize:14,fontWeight:FontWeight.w600)),
     const SizedBox(height:4),
     const Text(
       '支持多台电脑共用同一配对口令自动合并同步',
       style: TextStyle(fontSize: 12, color: AppColors.textSecondary),
     ),
     const SizedBox(height:10),
     if(android)FilledButton.icon(onPressed:_pairing?null:()=>_pair(scan:true),
       icon:const Icon(Icons.qr_code_scanner),label:Text(_pairing?'配对中…':'扫码配对')),
     OutlinedButton.icon(onPressed:_pairing?null:()=>_pair(),icon:const Icon(Icons.link),label:const Text('粘贴口令配对')),
   ],
 )),
                _MoreRow(
                  key: const ValueKey('more_qingsong_board_row'),
                  icon: Icons.event_note_outlined,
                  title: '查看全部日程',
                  onTap: () => context.push(Routes.qingsongBoard),
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  key: const ValueKey('more_qingsong_sync_row'),
                  icon: Icons.sync,
                  title: '立即同步',
                  subtitle: _formatSyncSubtitle(qsConfig, qsSync),
                  trailing: qsSync.syncing
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : null,
                  onTap: qsSync.syncing ? null : _syncQingsongNow,
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  icon: Icons.auto_awesome,
                  title: '让电脑现在整理',
                  onTap: () async {
                    final message = await ref
                        .read(qingsongSyncProvider.notifier)
                        .triggerRemoteOrganize();
                    _showSnack(message);
                  },
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text('推送与提醒', style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
          SectionCard(
            child: Column(
              children: [
                if (android)
                  _MoreRow(
                    key: const ValueKey('more_notification_health_row'),
                    icon: Icons.notifications_active_outlined,
                    title: '通知与后台体检',
                    subtitle: notificationHealthSummary(health, qsConfig),
                    onTap: () {
                      ref.invalidate(notificationHealthProvider);
                      showNotificationHealthSheet(context);
                    },
                  ),
                toggle(
                  '新日程与定时汇总弹窗',
                  qsConfig.pushAlertEnabled,
                  (c, v) => c.copyWith(pushAlertEnabled: v),
                  permission: true,
                ),
                toggle(
                  '截止前本地提醒',
                  qsConfig.deadlineReminderEnabled,
                  (c, v) => c.copyWith(deadlineReminderEnabled: v),
                  subtitle: qsConfig.deadlineReminderMinutes
                      .map((m) => _options[m] ?? (m % 1440 == 0 ? '${m ~/ 1440} 天' : '$m 分钟'))
                      .join('、'),
                  onTap: () => _pickMinutes(qsConfig),
                  permission: true,
                ),
                if (android) ...[
                  toggle(
                    '后台定时拉取（每 15 分钟）',
                    qsConfig.backgroundSyncEnabled,
                    (c, v) => c.copyWith(backgroundSyncEnabled: v),
                    subtitle: '实际间隔由系统调度',
                  ),
                  toggle(
                    '后台实时推送常驻（秒级送达）',
                    qsConfig.realtimeForegroundService,
                    (c, v) => c.copyWith(realtimeForegroundService: v),
                    subtitle: '受系统运行时限和省电策略影响',
                    permission: true,
                  ),
                  _MoreRow(
                    icon: Icons.battery_charging_full,
                    title: '电池优化白名单设置',
                    onTap: () async {
                      final bridge = ref.read(nativeBridgeProvider);
                      if (await bridge.isIgnoringBatteryOptimizations()) {
                        _showSnack('已加入电池优化白名单');
                      } else if (!await bridge.openBatteryOptimizationSettings()) {
                        _showSnack('请在系统电池设置中允许后台运行');
                      }
                    },
                  ),
                ],
              ],
            ),
          ),
          SectionCard(
            child: Column(
              children: [
                _MoreRow(
                  key: const ValueKey('qingsong_manual'),
                  icon: Icons.tune,
                  title: '高级连接',
                  trailing: Icon(_manual ? Icons.expand_less : Icons.expand_more),
                  onTap: () => setState(() => _manual = !_manual),
                ),
                if (_manual) ...[
                toggle(
                  '自动同步',
                  qsConfig.autoSync,
                  (c, v) => c.copyWith(autoSync: v),
                  subtitle: '启动和修改日程时与电脑同步',
                  key: const ValueKey('more_qingsong_autosync_row'),
                ),
                _MoreRow(
                  key: const ValueKey('more_qingsong_test_row'),
                  icon: Icons.wifi_tethering_outlined,
                  title: '测试连接',
                  trailing: _testingQingsong
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Text(
                          qsConfig.isConfigured ? '检测' : '未配对',
                          style: TextStyle(
                            color: qsConfig.isConfigured ? AppColors.primary : AppColors.textHint,
                            fontSize: 14,
                          ),
                        ),
                  onTap: _testingQingsong ? null : _testQingsongConnection,
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                  Wrap(
                    spacing: 6,
                    children: [
                      for (final mode in modes.entries)
                        ChoiceChip(
                          label: Text(mode.value),
                          selected: mode.key == qsConfig.connectionMode,
                          onSelected: (_) => settings.change(
                            (c) => c.copyWith(connectionMode: mode.key, lastTransport: ''),
                          ),
                        ),
                    ],
                  ),
                  _MoreRow(
                    key: const ValueKey('more_qingsong_address_row'),
                    icon: Icons.computer_outlined,
                    title: '电脑地址',
                    subtitle: qsConfig.address.isEmpty
                        ? '未配置，如 192.168.1.8:7790'
                        : qsConfig.address,
                    onTap: () => _editQingsongAddressDialog(qsConfig.address),
                  ),
                  const Divider(height: 1, thickness: 1, color: AppColors.divider),
                  _MoreRow(
                    key: const ValueKey('more_qingsong_token_row'),
                    icon: Icons.vpn_key_outlined,
                    title: '配对码',
                    subtitle: qsConfig.token.isEmpty ? '未配置，在电脑配对页查看' : qsConfig.token,
                    onTap: () => _editQingsongTokenDialog(qsConfig.token),
                  ),
                  const Divider(height: 1, thickness: 1, color: AppColors.divider),
                  _MoreRow(
                    icon: Icons.cloud_outlined,
                    title: '中继服务器地址',
                    subtitle: qsConfig.relayUrl,
                    onTap: () => _editRelay(qsConfig, false),
                  ),
                  _MoreRow(
                    icon: Icons.lock_outline,
                    title: '跨网密钥',
                    subtitle: qsConfig.hasRelayConfig ? '已配置' : '未配置',
                    onTap: () => _editRelay(qsConfig, true),
                  ),

 if(qsConfig.isConfigured)_MoreRow(icon:Icons.link_off,title:'解除配对',onTap:()async{
   final ok=await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
     title:const Text('解除配对？'),content:const Text('将停止同步和后台推送，手机上的日程会保留。'),
     actions:[TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('取消')),
       FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('解除配对'))],
   ));
   if(ok==true && mounted)await settings.clearConnection();
 }),
                ],
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text('应用更新', style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
          SectionCard(
            child: Column(
              children: [
                _MoreRow(
                  key: const ValueKey('more_check_update_row'),
                  icon: Icons.system_update_outlined,
                  title: '检查更新',
                  subtitle: prefetch.isReady
                      ? '新版本已下载完成，点击立即安装'
                      : (prefetch.status == UpdatePrefetchStatus.downloading &&
                              prefetch.release != null
                          ? '正在后台预下载 ${prefetch.release!.tagName}…'
                          : null),
                  trailing: _checking
                      ? const SizedBox(
                          width: 20,
                          height: 20,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : prefetch.isReady
                          ? Container(
                              key: const ValueKey('more_update_ready_badge'),
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                              decoration: BoxDecoration(
                                color: AppColors.done.withValues(alpha: 0.12),
                                borderRadius: BorderRadius.circular(12),
                              ),
                              child: Text(
                                '${prefetch.release!.tagName} 已就绪',
                                style: const TextStyle(
                                  color: AppColors.done,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            )
                          : Text(
                              version.displayName,
                              style: const TextStyle(color: AppColors.primary, fontSize: 14),
                            ),
                  onTap: _checking ? null : _checkUpdate,
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  key: const ValueKey('more_auto_check_row'),
                  icon: Icons.autorenew,
                  title: '启动时自动检查更新',
                  trailing: Switch(
                    value: config.autoCheck,
                    onChanged: (v) => ref.read(updateConfigProvider.notifier).setAutoCheck(v),
                  ),
                  onTap: () =>
                      ref.read(updateConfigProvider.notifier).setAutoCheck(!config.autoCheck),
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  key: const ValueKey('more_auto_prefetch_row'),
                  icon: Icons.cloud_outlined,
                  title: 'Wi-Fi 下后台预下载更新',
                  subtitle: '新版本在后台悄悄下好，点击即可秒装',
                  trailing: Switch(
                    value: config.autoPrefetchOnWifi,
                    onChanged: (v) =>
                        ref.read(updateConfigProvider.notifier).setAutoPrefetchOnWifi(v),
                  ),
                  onTap: () => ref
                      .read(updateConfigProvider.notifier)
                      .setAutoPrefetchOnWifi(!config.autoPrefetchOnWifi),
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  key: const ValueKey('more_repo_row'),
                  icon: Icons.code,
                  title: 'GitHub 仓库',
                  subtitle: config.hasValidRepo ? config.repo : '未配置，点击填写 owner/repo',
                  onTap: () => _editRepoDialog(config.repo),
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  key: const ValueKey('more_mirror_row'),
                  icon: Icons.bolt_outlined,
                  title: '下载加速前缀',
                  subtitle: config.mirrorPrefix.isEmpty ? '直连 GitHub' : config.mirrorPrefix,
                  onTap: () => _editMirrorDialog(config.mirrorPrefix),
                ),
              ],
            ),
          ),
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 12, 20, 4),
            child: Text('关于', style: TextStyle(fontSize: 13, color: AppColors.textSecondary)),
          ),
          SectionCard(
            child: Column(
              children: [
                _MoreRow(
                  key: const ValueKey('more_settings_row'),
                  icon: Icons.tune,
                  title: '应用设置',
                  subtitle: '项目排序、卡片风格布局、日历颜色、密码与备份',
                  onTap: () => context.push(Routes.settings),
                ),
                const Divider(height: 1, thickness: 1, color: AppColors.divider),
                _MoreRow(
                  icon: Icons.info_outline,
                  title: '开源图标与数据说明',
                  onTap: _showAttributionDialog,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MoreRow extends StatelessWidget {
  const _MoreRow({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        child: Row(
          children: [
            Icon(icon, color: AppColors.textSecondary, size: 22),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(title, style: const TextStyle(fontSize: 16, color: AppColors.textPrimary)),
                  if (subtitle != null) ...[
                    const SizedBox(height: 2),
                    Text(
                      subtitle!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13, color: AppColors.textSecondary),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            ?trailing,
            if (trailing == null)
              const Icon(Icons.chevron_right, color: AppColors.textHint, size: 22),
          ],
        ),
      ),
    );
  }
}

/// Owns its [TextEditingController] so disposal waits until the dialog exit animation finishes.
class _TextPromptDialog extends StatefulWidget {
  const _TextPromptDialog({
    required this.title,
    required this.description,
    required this.initialValue,
    required this.hintText,
    this.fieldKey,
    this.clearLabel,
    this.uppercase = false,
    this.private = false,
    this.presets = const [],
  });

  final String title;
  final String description;
  final String initialValue;
  final String hintText;
  final Key? fieldKey;
  final String? clearLabel;
  final bool uppercase;
  final bool private;
  final List<({String label, String value})> presets;

  @override
  State<_TextPromptDialog> createState() => _TextPromptDialogState();
}

class _TextPromptDialogState extends State<_TextPromptDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialValue);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      scrollable: true,
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            widget.description,
            style: const TextStyle(fontSize: 13, color: AppColors.textSecondary, height: 1.4),
          ),
          if (widget.presets.isNotEmpty) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final preset in widget.presets)
                  ActionChip(
                    label: Text(preset.label, style: const TextStyle(fontSize: 12)),
                    backgroundColor: AppColors.inputFill,
                    side: BorderSide.none,
                    visualDensity: VisualDensity.compact,
                    onPressed: () {
                      _controller.text = preset.value;
                      _controller.selection = TextSelection.collapsed(offset: preset.value.length);
                    },
                  ),
              ],
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            key: widget.fieldKey,
            controller: _controller,
            autofocus: true,
            obscureText: widget.private,
            enableSuggestions: !widget.private,
            autocorrect: !widget.private,
            textCapitalization: widget.uppercase
                ? TextCapitalization.characters
                : TextCapitalization.none,
            decoration: InputDecoration(
              hintText: widget.hintText,
              border: const OutlineInputBorder(),
              isDense: true,
            ),
          ),
        ],
      ),
      actions: [
        if (widget.clearLabel != null)
          TextButton(
            onPressed: () => Navigator.of(context).pop(''),
            child: Text(widget.clearLabel!),
          ),
        TextButton(onPressed: () => Navigator.of(context).pop(), child: const Text('取消')),
        FilledButton(
          onPressed: () {
            final value = _controller.text.trim();
            Navigator.of(context).pop(widget.uppercase ? value.toUpperCase() : value);
          },
          child: const Text('保存'),
        ),
      ],
    );
  }
}
