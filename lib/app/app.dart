import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart' show GlobalCupertinoLocalizations;
import 'package:flutter_localizations/flutter_localizations.dart' show GlobalWidgetsLocalizations;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/platform/native_bridge.dart';
import '../features/qingsong/qingsong_config.dart';
import '../features/qingsong/qingsong_providers.dart';
import '../features/qingsong/qingsong_relay_client.dart';
import '../features/settings/passcode_page.dart';
import 'app_brand.dart';
import 'router.dart';
import 'theme/app_theme.dart';

class IBetterApp extends ConsumerStatefulWidget {
  const IBetterApp({super.key});

  @override
  ConsumerState<IBetterApp> createState() => _IBetterAppState();
}

class _IBetterAppState extends ConsumerState<IBetterApp> with WidgetsBindingObserver {
  StreamSubscription<RelaySnapshot>? _live;
  Timer? _retry;
  int _generation = 0;
  bool _active = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) unawaited(_resume(initial: true));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _active = true;
      unawaited(_resume());
    } else if (state != AppLifecycleState.inactive) {
      _active = false;
      _stop();
    }
  }

  void _stop() {
    _generation++;
    _retry?.cancel();
    unawaited(_live?.cancel());
    _live = null;
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _stop();
    super.dispose();
  }

  Future<void> _resume({bool initial = false}) async {
    _stop();
    final current = _generation;
    final c = await ref.read(qingsongConfigProvider.future);
    if (!mounted || current != _generation || !_active) return;
    final bridge = ref.read(nativeBridgeProvider);
    if (await bridge.consumeQingsongTab() && mounted) {
      unawaited(ref.read(routerProvider).push<void>(Routes.qingsongBoard));
    }
    if (!mounted || current != _generation) return;
    if (c.useRelay) {
      try {
        await ref.read(qingsongSyncProvider.notifier).importBackground();
      } catch (_) {
        // A malformed native cache must not prevent an online refresh.
      }
      if (!mounted || current != _generation || !_active) return;
    }
    final afterImport = await ref.read(qingsongConfigProvider.future);
    if (!mounted || current != _generation || !_active) return;
    await ref.read(qingsongConfigProvider.notifier).configureNative(afterImport);
    if (!mounted || current != _generation || !afterImport.useRelay) return;
    try {
      await ref.read(qingsongSyncProvider.notifier).catchUpMailbox();
    } catch (_) {
      // Transient network issues must not block live listener or local sync.
    }
    if (!mounted || current != _generation || !_active) return;
    final latest = await ref.read(qingsongConfigProvider.future);
    if (!mounted || current != _generation || !_active) return;
    if (latest.lastRelayEventId != afterImport.lastRelayEventId ||
        latest.lastSnapshotAt != afterImport.lastSnapshotAt ||
        latest.notifiedPushIds.length != afterImport.notifiedPushIds.length) {
      await ref.read(qingsongConfigProvider.notifier).configureNative(latest);
      if (!mounted || current != _generation || !_active) return;
    }
    _listen(current);
    if (initial && latest.autoSync) {
      unawaited(ref.read(qingsongSyncProvider.notifier).sync(silent: true));
    }
  }

  void _listen(int current) {
    if (!mounted || !_active || current != _generation) return;
    final c = ref.read(qingsongConfigProvider).asData?.value;
    if (c == null || !c.useRelay) return;
    final client = QingsongRelayClient(secret: c.relaySecret, relayUrl: c.relayUrl);
    _live = client
        .watchLiveEvents(since: c.lastRelayEventId.isEmpty ? null : c.lastRelayEventId)
        .listen(
          (snapshot) async {
            if (!mounted || current != _generation) return;
            try {
              await ref.read(qingsongSyncProvider.notifier).receive(snapshot, c);
            } catch (_) {
              // Leave the previous cursor intact so a later reconnect can retry.
            }
          },
          onError: (Object _) {},
          onDone: () {
            if (mounted && current == _generation) {
              _retry = Timer(const Duration(seconds: 5), () => _listen(current));
            }
          },
        );
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(qingsongConfigProvider, (before, after) {
      final old = before?.asData?.value;
      final next = after.asData?.value;
      if (_active && old != null && next != null && _connection(old) != _connection(next)) {
        unawaited(_resume());
      }
    });
    return MaterialApp.router(
      title: AppBrand.name,
      debugShowCheckedModeBanner: false,
      theme: AppTheme.light(),
      routerConfig: ref.watch(routerProvider),
      builder: (context, child) => AppLockGate(child: child ?? const SizedBox.shrink()),
      locale: const Locale('zh', 'CN'),
      supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
    );
  }
}

(String, String, bool) _connection(QingsongConfig c) => (c.relaySecret, c.relayUrl, c.useRelay);
