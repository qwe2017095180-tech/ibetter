import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'update_models.dart';
import 'update_service.dart';

final updateConfigStoreProvider = Provider<UpdateConfigStore>(
  (ref) => FileUpdateConfigStore(),
);

final updateServiceProvider = Provider<UpdateService>(
  (ref) => UpdateService(),
);

final currentAppVersionProvider = FutureProvider<AppVersion>(
  (ref) => ref.watch(updateServiceProvider).getCurrentVersion(),
);

class UpdateConfigNotifier extends AsyncNotifier<UpdateConfig> {
  @override
  Future<UpdateConfig> build() => ref.watch(updateConfigStoreProvider).load();

  Future<void> setRepo(String repo) async {
    final current = state.asData?.value ?? const UpdateConfig();
    final updated = current.copyWith(repo: repo.trim(), clearIgnoredTag: true);
    state = AsyncData(updated);
    await ref.read(updateConfigStoreProvider).save(updated);
  }

  Future<void> setMirrorPrefix(String prefix) async {
    final current = state.asData?.value ?? const UpdateConfig();
    final updated = current.copyWith(mirrorPrefix: prefix.trim());
    state = AsyncData(updated);
    await ref.read(updateConfigStoreProvider).save(updated);
  }

  Future<void> setAutoCheck(bool enabled) async {
    final current = state.asData?.value ?? const UpdateConfig();
    final updated = current.copyWith(autoCheck: enabled);
    state = AsyncData(updated);
    await ref.read(updateConfigStoreProvider).save(updated);
  }

  Future<void> setAutoPrefetchOnWifi(bool enabled) async {
    final current = state.asData?.value ?? const UpdateConfig();
    final updated = current.copyWith(autoPrefetchOnWifi: enabled);
    state = AsyncData(updated);
    await ref.read(updateConfigStoreProvider).save(updated);
  }

  Future<void> ignoreTag(String tag) async {
    final current = state.asData?.value ?? const UpdateConfig();
    final updated = current.copyWith(ignoredTag: tag);
    state = AsyncData(updated);
    await ref.read(updateConfigStoreProvider).save(updated);
  }
}

final updateConfigProvider = AsyncNotifierProvider<UpdateConfigNotifier, UpdateConfig>(
  UpdateConfigNotifier.new,
);

enum UpdatePrefetchStatus {
  idle,
  checking,
  downloading,
  ready,
  error,
}

class UpdatePrefetchState {
  const UpdatePrefetchState({
    this.status = UpdatePrefetchStatus.idle,
    this.release,
    this.currentVersion,
    this.preparedApkPath,
    this.receivedBytes = 0,
    this.totalBytes = 0,
  });

  final UpdatePrefetchStatus status;
  final ReleaseInfo? release;
  final AppVersion? currentVersion;
  final String? preparedApkPath;
  final int receivedBytes;
  final int totalBytes;

  bool get isReady =>
      status == UpdatePrefetchStatus.ready &&
      release != null &&
      preparedApkPath != null &&
      preparedApkPath!.isNotEmpty;

  UpdatePrefetchState copyWith({
    UpdatePrefetchStatus? status,
    ReleaseInfo? release,
    bool clearRelease = false,
    AppVersion? currentVersion,
    bool clearCurrentVersion = false,
    String? preparedApkPath,
    bool clearPreparedApkPath = false,
    int? receivedBytes,
    int? totalBytes,
  }) {
    return UpdatePrefetchState(
      status: status ?? this.status,
      release: clearRelease ? null : (release ?? this.release),
      currentVersion: clearCurrentVersion ? null : (currentVersion ?? this.currentVersion),
      preparedApkPath: clearPreparedApkPath ? null : (preparedApkPath ?? this.preparedApkPath),
      receivedBytes: receivedBytes ?? this.receivedBytes,
      totalBytes: totalBytes ?? this.totalBytes,
    );
  }
}

class UpdatePrefetchNotifier extends Notifier<UpdatePrefetchState> {
  String? _inFlightTag;
  Future<UpdatePrefetchState>? _inFlightCheck;
  int _runCounter = 0;

  @override
  UpdatePrefetchState build() {
    _inFlightTag = null;
    _inFlightCheck = null;
    _runCounter = 0;
    return const UpdatePrefetchState();
  }

  void clear() {
    _runCounter++;
    _inFlightTag = null;
    _inFlightCheck = null;
    state = const UpdatePrefetchState();
  }

  void markReady({
    required ReleaseInfo release,
    required AppVersion currentVersion,
    required String preparedApkPath,
  }) {
    final size = release.assetSizeBytes;
    state = UpdatePrefetchState(
      status: UpdatePrefetchStatus.ready,
      release: release,
      currentVersion: currentVersion,
      preparedApkPath: preparedApkPath,
      receivedBytes: size,
      totalBytes: size,
    );
  }

  /// Checks for updates and, when an eligible new release exists on Wi-Fi with
  /// [UpdateConfig.autoPrefetchOnWifi] enabled, silently downloads and verifies
  /// its APK in the background.
  Future<UpdatePrefetchState> checkAndPrefetch({bool allowIgnored = false}) {
    final existing = _inFlightCheck;
    if (existing != null) return existing;

    final runId = ++_runCounter;
    final future = _runCheckAndPrefetchGuarded(
      runId: runId,
      allowIgnored: allowIgnored,
    );
    _inFlightCheck = future;
    return future;
  }

  Future<UpdatePrefetchState> _runCheckAndPrefetchGuarded({
    required int runId,
    required bool allowIgnored,
  }) async {
    try {
      return await _runCheckAndPrefetch(runId: runId, allowIgnored: allowIgnored);
    } finally {
      if (_runCounter == runId) {
        _inFlightCheck = null;
      }
    }
  }

  Future<UpdatePrefetchState> _runCheckAndPrefetch({
    required int runId,
    required bool allowIgnored,
  }) async {
    final service = ref.read(updateServiceProvider);
    final config = await ref.read(updateConfigProvider.future);
    if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();

    if (!config.hasValidRepo) {
      state = const UpdatePrefetchState();
      return state;
    }

    if (_inFlightTag != null && state.status == UpdatePrefetchStatus.downloading) {
      return state;
    }

    state = state.copyWith(status: UpdatePrefetchStatus.checking);

    final result = await service.checkForUpdate(config);
    if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();

    if (result.status == UpdateCheckStatus.upToDate) {
      await service.cleanupStaleApks();
      if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
      state = UpdatePrefetchState(
        status: UpdatePrefetchStatus.idle,
        currentVersion: result.currentVersion,
      );
      return state;
    }

    if (result.status != UpdateCheckStatus.updateAvailable || result.release == null) {
      state = UpdatePrefetchState(
        status: result.status == UpdateCheckStatus.error
            ? UpdatePrefetchStatus.error
            : UpdatePrefetchStatus.idle,
        currentVersion: result.currentVersion,
      );
      return state;
    }

    final release = result.release!;
    if (!allowIgnored && release.tagName == config.ignoredTag) {
      state = UpdatePrefetchState(
        status: UpdatePrefetchStatus.idle,
        currentVersion: result.currentVersion,
      );
      return state;
    }

    final cachedPath = await service.getPreparedApkPath(release);
    if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
    if (cachedPath != null) {
      final verifiedPath = await service.prefetchRelease(release, config) ?? cachedPath;
      if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
      state = UpdatePrefetchState(
        status: UpdatePrefetchStatus.ready,
        release: release,
        currentVersion: result.currentVersion,
        preparedApkPath: verifiedPath,
        receivedBytes: release.assetSizeBytes,
        totalBytes: release.assetSizeBytes,
      );
      return state;
    }

    if (service.supportsInAppInstall &&
        config.autoPrefetchOnWifi &&
        await service.isOnWifi()) {
      if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
      if (_inFlightTag == release.tagName) {
        return state;
      }
      _inFlightTag = release.tagName;
      state = UpdatePrefetchState(
        status: UpdatePrefetchStatus.downloading,
        release: release,
        currentVersion: result.currentVersion,
        receivedBytes: 0,
        totalBytes: release.assetSizeBytes,
      );

      try {
        final preparedPath = await service.prefetchRelease(
          release,
          config,
          onProgress: (received, total) {
            if (!ref.mounted || _runCounter != runId || _inFlightTag != release.tagName) return;
            state = state.copyWith(
              receivedBytes: received,
              totalBytes: total > 0 ? total : state.totalBytes,
            );
          },
        );
        if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
        if (preparedPath != null) {
          state = UpdatePrefetchState(
            status: UpdatePrefetchStatus.ready,
            release: release,
            currentVersion: result.currentVersion,
            preparedApkPath: preparedPath,
            receivedBytes: release.assetSizeBytes,
            totalBytes: release.assetSizeBytes,
          );
          return state;
        }
        state = UpdatePrefetchState(
          status: UpdatePrefetchStatus.idle,
          release: release,
          currentVersion: result.currentVersion,
        );
        return state;
      } finally {
        if (_inFlightTag == release.tagName) {
          _inFlightTag = null;
        }
      }
    }

    if (!ref.mounted || _runCounter != runId) return const UpdatePrefetchState();
    state = UpdatePrefetchState(
      status: UpdatePrefetchStatus.idle,
      release: release,
      currentVersion: result.currentVersion,
    );
    return state;
  }
}

final updatePrefetchProvider = NotifierProvider<UpdatePrefetchNotifier, UpdatePrefetchState>(
  UpdatePrefetchNotifier.new,
);
