import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ibetter/app/theme/app_theme.dart';
import 'package:ibetter/features/more/more_page.dart';
import 'package:ibetter/features/updates/update_dialog.dart';
import 'package:ibetter/features/updates/update_models.dart';
import 'package:ibetter/features/updates/update_providers.dart';
import 'package:ibetter/features/updates/update_service.dart';
import 'package:material_ui/material_ui.dart';

class _MemoryConfigStore implements UpdateConfigStore {
  _MemoryConfigStore([this._config = const UpdateConfig()]);
  UpdateConfig _config;

  @override
  Future<UpdateConfig> load() async => _config;

  @override
  Future<void> save(UpdateConfig config) async {
    _config = config;
  }
}

class _FakePlatform implements UpdatePlatformAdapter {
  _FakePlatform({
    required this.cacheDir,
    this.installResult = InstallResult.launched,
    this.isAndroid = true,
    this.wifiConnected = true,
  });

  final Directory cacheDir;
  InstallResult installResult;
  @override
  final bool isAndroid;
  bool wifiConnected;
  final List<String> installedPaths = [];
  final List<String> openedUrls = [];

  @override
  Future<AppVersion> getAppVersion() async =>
      const AppVersion(major: 1, minor: 0, patch: 0, buildNumber: 1);

  @override
  Future<Directory> getUpdatesCacheDir() async => cacheDir;

  @override
  Future<InstallResult> installApk(String filePath) async {
    installedPaths.add(filePath);
    return installResult;
  }

  @override
  Future<bool> openUrl(String url) async {
    openedUrls.add(url);
    return true;
  }

  @override
  Future<bool> isOnWifi() async => wifiConnected;
}

class _StubUpdateService extends UpdateService {
  _StubUpdateService({
    required this.checkResult,
    required this.downloadHandler,
    required super.platform,
  });

  final UpdateCheckResult checkResult;
  int checkCalls = 0;
  final Future<String> Function(
    ReleaseInfo release,
    UpdateConfig config,
    void Function(int received, int total)? onProgress,
  ) downloadHandler;

  @override
  Future<UpdateCheckResult> checkForUpdate(UpdateConfig config) async {
    checkCalls++;
    return checkResult;
  }

  @override
  Future<String> downloadApk(
    ReleaseInfo release,
    UpdateConfig config, {
    void Function(int received, int total)? onProgress,
    void Function(String status)? onStatus,
  }) =>
      downloadHandler(release, config, onProgress);
}

List<int> _fakeApkBytes(int length, {int seed = 1}) {
  final bytes = List<int>.generate(length, (i) => (i * seed) % 256);
  if (length >= 4) {
    bytes[0] = 0x50;
    bytes[1] = 0x4B;
    bytes[2] = 0x03;
    bytes[3] = 0x04;
  }
  return bytes;
}

class _PassthroughHttpOverrides extends HttpOverrides {}

void main() {
  group('AppVersion & ReleaseInfo', () {
    test('parses and compares semantic versions and build numbers', () {
      final v100 = AppVersion.tryParse('1.0.0+1')!;
      final v100Tag = AppVersion.tryParse('v1.0.0')!;
      final v100b2 = AppVersion.tryParse('v1.0.0+2')!;
      final v101 = AppVersion.tryParse('v1.0.1')!;
      final v120 = AppVersion.tryParse('v1.2.0-beta')!;

      expect(v100Tag.isNewerThan(v100), isFalse);
      expect(v100b2.isNewerThan(v100), isTrue);
      expect(v101.isNewerThan(v100), isTrue);
      expect(v120.isNewerThan(v101), isTrue);
      expect(AppVersion.tryParse('not-a-version'), isNull);
    });

    test('parses GitHub release JSON with APK asset', () {
      final info = ReleaseInfo.fromGitHubJson({
        'tag_name': 'v1.0.2',
        'name': 'iBetter v1.0.2',
        'body': '- 新增应用内更新',
        'assets': [
          {
            'name': 'checksums.txt',
            'size': 128,
            'browser_download_url': 'https://example.com/checksums.txt',
          },
          {
            'name': 'ibetter-v1.0.2.apk',
            'size': 25000000,
            'browser_download_url': 'https://example.com/ibetter-v1.0.2.apk',
          },
        ],
      });

      expect(info, isNotNull);
      expect(info!.tagName, 'v1.0.2');
      expect(info.version, const AppVersion(major: 1, minor: 0, patch: 2));
      expect(info.assetName, 'ibetter-v1.0.2.apk');
      expect(info.assetSizeBytes, 25000000);
      expect(info.changelog, '- 新增应用内更新');
    });

    test('UpdateConfig defaults to mirror, migrates legacy empty config, and preserves explicit direct', () {
      expect(UpdateConfig.isValidRepo('alice/ibetter'), isTrue);
      expect(UpdateConfig.isValidRepo('invalid'), isFalse);
      expect(UpdateConfig.isValidRepo('alice/i better'), isFalse);

      // Fresh installs default to gh-proxy.com mirror.
      const fresh = UpdateConfig();
      expect(fresh.mirrorPrefix, 'https://gh-proxy.com/');
      expect(
        fresh.resolveDownloadUrl('https://github.com/alice/ibetter/releases/download/v1.0.1/app.apk'),
        'https://gh-proxy.com/https://github.com/alice/ibetter/releases/download/v1.0.1/app.apk',
      );

      // Legacy v1 configs without mirrorSchemaVersion migrate empty -> default mirror.
      final migrated = UpdateConfig.fromJson(const {
        'repo': 'alice/ibetter',
        'mirrorPrefix': '',
      });
      expect(migrated.mirrorPrefix, 'https://gh-proxy.com/');

      // v2 configs preserve explicit choice to use direct GitHub ('').
      final explicitDirect = const UpdateConfig(repo: 'alice/ibetter', mirrorPrefix: '').toJson();
      expect(UpdateConfig.fromJson(explicitDirect).mirrorPrefix, '');

      const cfg = UpdateConfig(repo: 'alice/ibetter', mirrorPrefix: 'https://gh-proxy.com');
      expect(
        cfg.resolveDownloadUrl('https://github.com/alice/ibetter/releases/download/v1.0.1/app.apk'),
        'https://gh-proxy.com/https://github.com/alice/ibetter/releases/download/v1.0.1/app.apk',
      );
    });
  });

  test('UpdateService downloads APK with progress via local HTTP server and cleans old APKs',
      () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final tmpDir = await Directory.systemTemp.createTemp('ibetter_update_test_');
      final oldApk = File('${tmpDir.path}/old.apk')..writeAsStringSync('old');
      final payload = _fakeApkBytes(16384);

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentLength = payload.length
          ..add(payload);
        req.response.close();
      });

      try {
        final platform = _FakePlatform(cacheDir: tmpDir);
        final service = UpdateService(platform: platform);
        final release = ReleaseInfo(
          tagName: 'v1.1.0',
          version: const AppVersion(major: 1, minor: 1, patch: 0),
          title: 'v1.1.0',
          changelog: '更新日志',
          apkUrl: 'http://127.0.0.1:${server.port}/ibetter-v1.1.0.apk',
          assetName: 'ibetter-v1.1.0.apk',
          assetSizeBytes: payload.length,
        );

        final progressEvents = <(int, int)>[];
        final path = await service.downloadApk(
          release,
          const UpdateConfig(repo: 'alice/ibetter'),
          onProgress: (r, t) => progressEvents.add((r, t)),
        );

        expect(await oldApk.exists(), isFalse);
        expect(File(path).readAsBytesSync(), payload);
        expect(progressEvents, isNotEmpty);
        expect(progressEvents.last.$1, payload.length);

        final res = await service.installApk(path);
        expect(res, InstallResult.launched);
        expect(platform.installedPaths, [path]);
      } finally {
        await server.close(force: true);
        await tmpDir.delete(recursive: true);
      }
    }, _PassthroughHttpOverrides());
  });

  testWidgets('MorePage allows configuring repo, checking update, and running download + install',
      (tester) async {
    final tmpDir = Directory.systemTemp.createTempSync('ibetter_more_test_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final store = _MemoryConfigStore(const UpdateConfig(repo: 'alice/ibetter'));
    final platform = _FakePlatform(
      cacheDir: tmpDir,
      installResult: InstallResult.permissionRequired,
    );
    final release = ReleaseInfo(
      tagName: 'v1.2.0',
      version: const AppVersion(major: 1, minor: 2, patch: 0),
      title: 'iBetter v1.2.0',
      changelog: '1. 支持应用内更新\n2. 性能优化',
      apkUrl: 'https://example.com/ibetter-v1.2.0.apk',
      assetName: 'ibetter-v1.2.0.apk',
      assetSizeBytes: 2048,
    );
    final fakeApk = File('${tmpDir.path}/ibetter-v1.2.0.apk')
      ..writeAsBytesSync(utf8.encode('apk-data'));

    final service = _StubUpdateService(
      platform: platform,
      checkResult: UpdateCheckResult(
        status: UpdateCheckStatus.updateAvailable,
        currentVersion: const AppVersion(major: 1, minor: 0, patch: 0, buildNumber: 1),
        release: release,
      ),
      downloadHandler: (rel, cfg, onProgress) async {
        onProgress?.call(1024, 2048);
        onProgress?.call(2048, 2048);
        return fakeApk.path;
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          updateConfigStoreProvider.overrideWithValue(store),
          updateServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const MorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('更多'), findsOneWidget);
    await tester.scrollUntilVisible(find.byKey(const ValueKey('more_repo_row')), 250);
    await tester.pumpAndSettle();
    expect(find.text('alice/ibetter'), findsOneWidget);

    // Tap manual update check -> update dialog pops up.
    await tester.ensureVisible(find.byKey(const ValueKey('more_check_update_row')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('more_check_update_row')));
    await tester.pumpAndSettle();

    expect(find.text('发现新版本 v1.2.0'), findsOneWidget);
    expect(find.textContaining('支持应用内更新'), findsOneWidget);

    // Tap 立即更新 -> downloads & prompts for unknown-sources permission.
    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();

    expect(find.text('继续安装'), findsOneWidget);
    expect(platform.installedPaths, [fakeApk.path]);

    // After permission granted, tap 继续安装 -> launched.
    platform.installResult = InstallResult.launched;
    await tester.tap(find.text('继续安装'));
    await tester.pumpAndSettle();
    expect(find.text('重新拉起安装'), findsOneWidget);
  });

  test('formatUpdateError hides signed redirect URLs and maps network failures cleanly', () {
    final longUri = Uri.parse(
      'https://release-assets.githubusercontent.com/asset/123?sig=abc&jwt=eyJhbGciOiJIUzI1NiJ9.very-long-token',
    );
    final formatted = formatUpdateError(
      HttpException('Connection closed while receiving data', uri: longUri),
    );
    expect(formatted, contains('下载连接中途断开'));
    expect(formatted, isNot(contains('release-assets')));
    expect(formatted, isNot(contains('jwt=')));

    expect(
      formatUpdateError(const SocketException('Failed host lookup')),
      contains('网络连接失败'),
    );
    expect(
      formatUpdateError(const HttpException('下载失败（HTTP 502）')),
      contains('HTTP 502'),
    );
  });

  test('UpdateService resumes interrupted APK download via HTTP Range 206', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final tmpDir = await Directory.systemTemp.createTemp('ibetter_resume_test_');
      final payload = _fakeApkBytes(24576, seed: 7);
      final splitAt = 10000;
      var requestCount = 0;

      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        requestCount++;
        final range = req.headers.value(HttpHeaders.rangeHeader);
        if (requestCount == 1) {
          // Simulate mid-transfer disconnect after sending partial bytes.
          final socket = await req.response.detachSocket(writeHeaders: false);
          socket.write(
            'HTTP/1.1 200 OK\r\n'
            'Content-Length: ${payload.length}\r\n'
            'Connection: close\r\n'
            '\r\n',
          );
          socket.add(payload.sublist(0, splitAt));
          await socket.flush();
          socket.destroy();
          return;
        }
        expect(range, 'bytes=$splitAt-');
        final rest = payload.sublist(splitAt);
        req.response
          ..statusCode = HttpStatus.partialContent
          ..headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $splitAt-${payload.length - 1}/${payload.length}',
          )
          ..headers.contentLength = rest.length
          ..add(rest);
        await req.response.close();
      });

      try {
        final platform = _FakePlatform(cacheDir: tmpDir);
        final service = UpdateService(
          platform: platform,
          retryDelay: Duration.zero,
        );
        final release = ReleaseInfo(
          tagName: 'v1.2.2',
          version: const AppVersion(major: 1, minor: 2, patch: 2),
          title: 'v1.2.2',
          changelog: '断点续传测试',
          apkUrl: 'http://127.0.0.1:${server.port}/qingsong-v1.2.2.apk',
          assetName: 'qingsong-v1.2.2.apk',
          assetSizeBytes: payload.length,
        );

        final statuses = <String>[];
        final path = await service.downloadApk(
          release,
          const UpdateConfig(repo: 'alice/ibetter'),
          onStatus: statuses.add,
        );

        expect(requestCount, 2);
        expect(File(path).readAsBytesSync(), payload);
        expect(statuses.any((s) => s.contains('断点续传')), isTrue);
      } finally {
        await server.close(force: true);
        await tmpDir.delete(recursive: true);
      }
    }, _PassthroughHttpOverrides());
  });

  test('UpdateService rejects HTML error pages returned by broken mirrors', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      final tmpDir = await Directory.systemTemp.createTemp('ibetter_html_test_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((req) async {
        req.response
          ..statusCode = HttpStatus.ok
          ..headers.contentType = ContentType.html
          ..write('<html><body>Rate limited</body></html>');
        await req.response.close();
      });

      try {
        final service = UpdateService(
          platform: _FakePlatform(cacheDir: tmpDir),
          maxAttemptsPerSource: 1,
          retryDelay: Duration.zero,
        );
        final release = ReleaseInfo(
          tagName: 'v1.2.2',
          version: const AppVersion(major: 1, minor: 2, patch: 2),
          title: 'v1.2.2',
          changelog: 'test',
          apkUrl: 'http://127.0.0.1:${server.port}/app.apk',
          assetName: 'app.apk',
          assetSizeBytes: 1000,
        );

        await expectLater(
          service.downloadApk(release, const UpdateConfig(repo: 'alice/ibetter')),
          throwsA(
            isA<HttpException>().having(
              (e) => e.message,
              'message',
              contains('非安装包内容'),
            ),
          ),
        );
      } finally {
        await server.close(force: true);
        await tmpDir.delete(recursive: true);
      }
    }, _PassthroughHttpOverrides());
  });

  testWidgets('UpdateDialog defaults to mirror, shows sanitized error, switches mirror, and falls back to browser',
      (tester) async {
    final tmpDir = Directory.systemTemp.createTempSync('ibetter_err_dialog_');
    addTearDown(() => tmpDir.deleteSync(recursive: true));

    final store = _MemoryConfigStore(const UpdateConfig(repo: 'alice/ibetter'));
    final platform = _FakePlatform(cacheDir: tmpDir);
    final release = ReleaseInfo(
      tagName: 'v1.2.2',
      version: const AppVersion(major: 1, minor: 2, patch: 2),
      title: '轻松打卡 v1.2.2',
      changelog: '修复下载断流',
      apkUrl: 'https://github.com/alice/ibetter/releases/download/v1.2.2/app.apk',
      assetName: 'app.apk',
      assetSizeBytes: 2048,
    );
    final fakeApk = File('${tmpDir.path}/app.apk')..writeAsBytesSync(utf8.encode('apk'));
    final seenMirrors = <String>[];

    final service = _StubUpdateService(
      platform: platform,
      checkResult: UpdateCheckResult(
        status: UpdateCheckStatus.updateAvailable,
        currentVersion: const AppVersion(major: 1, minor: 1, patch: 0, buildNumber: 2),
        release: release,
      ),
      downloadHandler: (rel, cfg, onProgress) async {
        seenMirrors.add(cfg.mirrorPrefix);
        if (cfg.mirrorPrefix == 'https://gh-proxy.com/') {
          throw HttpException(
            'Connection closed while receiving data',
            uri: Uri.parse('https://release-assets.githubusercontent.com/secret?jwt=verysecret'),
          );
        }
        return fakeApk.path;
      },
    );

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          updateConfigStoreProvider.overrideWithValue(store),
          updateServiceProvider.overrideWithValue(service),
        ],
        child: MaterialApp(
          theme: AppTheme.light(),
          home: const MorePage(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // MorePage displays default mirror prefix instead of direct GitHub.
    await tester.scrollUntilVisible(find.byKey(const ValueKey('more_mirror_row')), 250);
    await tester.pumpAndSettle();
    expect(find.text('https://gh-proxy.com/'), findsOneWidget);

    await tester.ensureVisible(find.byKey(const ValueKey('more_check_update_row')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('more_check_update_row')));
    await tester.pumpAndSettle();
    expect(find.text('下载线路：gh-proxy.com'), findsOneWidget);

    await tester.tap(find.text('立即更新'));
    await tester.pumpAndSettle();

    // Error is clean and does not leak signed URL / JWT.
    expect(find.byKey(const ValueKey('update_error_box')), findsOneWidget);
    expect(find.textContaining('下载连接中途断开'), findsOneWidget);
    expect(find.textContaining('verysecret'), findsNothing);

    // Browser download button uses configured mirror URL.
    await tester.tap(find.byKey(const ValueKey('update_browser_download_btn')));
    await tester.pumpAndSettle();
    expect(platform.openedUrls, ['https://gh-proxy.com/${release.apkUrl}']);

    // Tapping a different mirror chip saves it and retries successfully.
    await tester.tap(find.text('ghfast.top'));
    await tester.pumpAndSettle();
    expect(seenMirrors, ['https://gh-proxy.com/', 'https://ghfast.top/']);
    expect(find.text('重新拉起安装'), findsOneWidget);
  });

  group('Wi-Fi background prefetch & prepared APK verification', () {
    test('UpdateConfig autoPrefetchOnWifi defaults to true and round-trips JSON safely', () {
      const fresh = UpdateConfig();
      expect(fresh.autoPrefetchOnWifi, isTrue);

      // Legacy JSON without autoPrefetchOnWifi defaults to true.
      final legacy = UpdateConfig.fromJson(const {
        'repo': 'alice/ibetter',
        'mirrorPrefix': 'https://gh-proxy.com/',
        'mirrorSchemaVersion': 2,
      });
      expect(legacy.autoPrefetchOnWifi, isTrue);

      final disabled = fresh.copyWith(repo: 'alice/ibetter', autoPrefetchOnWifi: false);
      expect(disabled.autoPrefetchOnWifi, isFalse);

      final reloaded = UpdateConfig.fromJson(disabled.toJson());
      expect(reloaded.autoPrefetchOnWifi, isFalse);
      expect(reloaded.repo, 'alice/ibetter');
      expect(reloaded.autoCheck, isTrue);
    });

    test('getPreparedApkPath validates PK\\x03\\x04 magic & exact size and removes corrupt files',
        () async {
      final tmpDir = await Directory.systemTemp.createTemp('ibetter_prepared_check_');
      try {
        final service = UpdateService(platform: _FakePlatform(cacheDir: tmpDir));
        const release = ReleaseInfo(
          tagName: 'v1.7.5',
          version: AppVersion(major: 1, minor: 7, patch: 5),
          title: 'v1.7.5',
          changelog: '更新日志',
          apkUrl: 'https://example.com/ibetter-v1.7.5.apk',
          assetName: 'ibetter-v1.7.5.apk',
          assetSizeBytes: 1024,
        );
        final target = File('${tmpDir.path}/ibetter-v1.7.5.apk');

        // Missing file -> null.
        expect(await service.getPreparedApkPath(release), isNull);

        // HTML error payload with matching size -> rejected & deleted.
        final htmlBytes = utf8.encode('<html><body>rate limited</body></html>'.padRight(1024));
        target.writeAsBytesSync(htmlBytes);
        expect(await service.getPreparedApkPath(release), isNull);
        expect(target.existsSync(), isFalse);

        // Truncated APK starting with PK\x03\x04 -> rejected & deleted.
        target.writeAsBytesSync(_fakeApkBytes(512));
        expect(await service.getPreparedApkPath(release), isNull);
        expect(target.existsSync(), isFalse);

        // Empty file -> rejected & deleted.
        target.writeAsBytesSync(const []);
        expect(await service.getPreparedApkPath(release), isNull);
        expect(target.existsSync(), isFalse);

        // Valid magic & exact size -> returns path and preserves file.
        target.writeAsBytesSync(_fakeApkBytes(1024));
        final prepared = await service.getPreparedApkPath(release);
        expect(prepared, target.path);
        expect(target.existsSync(), isTrue);
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    test('downloadApk rejects octet-stream payload with invalid APK magic bytes', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('ibetter_bad_magic_');
        final bogusPayload = utf8.encode('NOT_A_ZIP_OR_APK_FILE_PAYLOAD_123456');
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.binary
            ..headers.contentLength = bogusPayload.length
            ..add(bogusPayload);
          await req.response.close();
        });

        try {
          final service = UpdateService(
            platform: _FakePlatform(cacheDir: tmpDir),
            maxAttemptsPerSource: 1,
            retryDelay: Duration.zero,
          );
          final release = ReleaseInfo(
            tagName: 'v1.7.5',
            version: const AppVersion(major: 1, minor: 7, patch: 5),
            title: 'v1.7.5',
            changelog: 'test',
            apkUrl: 'http://127.0.0.1:${server.port}/ibetter-v1.7.5.apk',
            assetName: 'ibetter-v1.7.5.apk',
            assetSizeBytes: bogusPayload.length,
          );

          await expectLater(
            service.downloadApk(release, const UpdateConfig(repo: 'alice/ibetter')),
            throwsA(
              isA<HttpException>().having(
                (e) => e.message,
                'message',
                contains('非安装包内容'),
              ),
            ),
          );
          expect(File('${tmpDir.path}/ibetter-v1.7.5.apk').existsSync(), isFalse);
        } finally {
          await server.close(force: true);
          await tmpDir.delete(recursive: true);
        }
      }, _PassthroughHttpOverrides());
    });

    test(
        'prefetchRelease downloads on Wi-Fi, reuses cache with 0 requests, skips non-Wi-Fi/disabled, and cleans stale APKs',
        () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final tmpDir = await Directory.systemTemp.createTemp('ibetter_prefetch_test_');
        final payload = _fakeApkBytes(12288, seed: 3);
        var requestCount = 0;

        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          requestCount++;
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType.binary
            ..headers.contentLength = payload.length
            ..add(payload);
          await req.response.close();
        });

        try {
          final oldApk = File('${tmpDir.path}/ibetter-v1.7.3.apk')
            ..writeAsBytesSync(_fakeApkBytes(256));
          final oldPart = File('${tmpDir.path}/ibetter-v1.7.3.apk.part')
            ..writeAsBytesSync(_fakeApkBytes(128));
          final manifestFile = File('${tmpDir.path}/${UpdateService.readyManifestFileName}')
            ..writeAsStringSync(
              jsonEncode({
                'tag': 'v1.7.3',
                'fileName': 'ibetter-v1.7.3.apk',
                'sizeBytes': 256,
                'downloadedAt': '2026-01-01T00:00:00.000Z',
              }),
            );

          final platform = _FakePlatform(cacheDir: tmpDir, wifiConnected: false);
          final service = UpdateService(platform: platform, retryDelay: Duration.zero);
          final release = ReleaseInfo(
            tagName: 'v1.7.5',
            version: const AppVersion(major: 1, minor: 7, patch: 5),
            title: '轻松打卡 v1.7.5',
            changelog: '支持 Wi-Fi 预下载',
            apkUrl: 'http://127.0.0.1:${server.port}/ibetter-v1.7.5.apk',
            assetName: 'ibetter-v1.7.5.apk',
            assetSizeBytes: payload.length,
          );

          // 1. Not on Wi-Fi -> skips download.
          expect(
            await service.prefetchRelease(release, const UpdateConfig(repo: 'alice/ibetter')),
            isNull,
          );
          expect(requestCount, 0);

          // 2. Wi-Fi on, but autoPrefetchOnWifi disabled -> skips download.
          platform.wifiConnected = true;
          expect(
            await service.prefetchRelease(
              release,
              const UpdateConfig(repo: 'alice/ibetter', autoPrefetchOnWifi: false),
            ),
            isNull,
          );
          expect(requestCount, 0);

          // 3. Wi-Fi on & enabled -> downloads, verifies, writes manifest, cleans old files.
          final progress = <(int, int)>[];
          final firstPath = await service.prefetchRelease(
            release,
            const UpdateConfig(repo: 'alice/ibetter'),
            onProgress: (r, t) => progress.add((r, t)),
          );
          expect(firstPath, '${tmpDir.path}/ibetter-v1.7.5.apk');
          expect(requestCount, 1);
          expect(progress, isNotEmpty);
          expect(File(firstPath!).readAsBytesSync(), payload);
          expect(oldApk.existsSync(), isFalse);
          expect(oldPart.existsSync(), isFalse);

          final manifest = jsonDecode(manifestFile.readAsStringSync()) as Map<String, dynamic>;
          expect(manifest['tag'], 'v1.7.5');
          expect(manifest['fileName'], 'ibetter-v1.7.5.apk');
          expect(manifest['sizeBytes'], payload.length);
          expect((manifest['downloadedAt'] as String).isNotEmpty, isTrue);

          // 4. Second call hits verified cache with zero network requests (even off Wi-Fi).
          platform.wifiConnected = false;
          final secondPath = await service.prefetchRelease(
            release,
            const UpdateConfig(repo: 'alice/ibetter'),
          );
          expect(secondPath, firstPath);
          expect(requestCount, 1);

          // 5. cleanupStaleApks without keepTag removes all cached APKs and manifest.
          await service.cleanupStaleApks();
          expect(File(firstPath).existsSync(), isFalse);
          expect(manifestFile.existsSync(), isFalse);
        } finally {
          await server.close(force: true);
          await tmpDir.delete(recursive: true);
        }
      }, _PassthroughHttpOverrides());
    });

    test('UpdatePrefetchNotifier cleans stale APKs when upToDate and marks cached APK ready',
        () async {
      final tmpDir = await Directory.systemTemp.createTemp('ibetter_prefetch_notifier_');
      try {
        final staleApk = File('${tmpDir.path}/ibetter-v1.0.0.apk')
          ..writeAsBytesSync(_fakeApkBytes(512));
        final store = _MemoryConfigStore(const UpdateConfig(repo: 'alice/ibetter'));
        final platform = _FakePlatform(cacheDir: tmpDir);
        final upToDateService = _StubUpdateService(
          platform: platform,
          checkResult: const UpdateCheckResult(
            status: UpdateCheckStatus.upToDate,
            currentVersion: AppVersion(major: 1, minor: 7, patch: 5, buildNumber: 16),
            message: '当前已是最新版本',
          ),
          downloadHandler: (_, _, _) async => throw StateError('must not download'),
        );

        final upToDateContainer = ProviderContainer(
          overrides: [
            updateConfigStoreProvider.overrideWithValue(store),
            updateServiceProvider.overrideWithValue(upToDateService),
          ],
        );
        addTearDown(upToDateContainer.dispose);

        final upToDateState =
            await upToDateContainer.read(updatePrefetchProvider.notifier).checkAndPrefetch();
        expect(upToDateState.status, UpdatePrefetchStatus.idle);
        expect(upToDateState.isReady, isFalse);
        expect(staleApk.existsSync(), isFalse);

        // When a newer release already has a valid cached APK on disk -> ready with 0 downloads.
        const release = ReleaseInfo(
          tagName: 'v1.7.5',
          version: AppVersion(major: 1, minor: 7, patch: 5),
          title: 'v1.7.5',
          changelog: '已缓存',
          apkUrl: 'https://example.com/ibetter-v1.7.5.apk',
          assetName: 'ibetter-v1.7.5.apk',
          assetSizeBytes: 2048,
        );
        final validApk = File('${tmpDir.path}/ibetter-v1.7.5.apk')
          ..writeAsBytesSync(_fakeApkBytes(2048));
        var downloadCalls = 0;
        final readyService = _StubUpdateService(
          platform: platform,
          checkResult: const UpdateCheckResult(
            status: UpdateCheckStatus.updateAvailable,
            currentVersion: AppVersion(major: 1, minor: 7, patch: 4, buildNumber: 15),
            release: release,
          ),
          downloadHandler: (_, _, _) async {
            downloadCalls++;
            return validApk.path;
          },
        );

        final readyContainer = ProviderContainer(
          overrides: [
            updateConfigStoreProvider.overrideWithValue(store),
            updateServiceProvider.overrideWithValue(readyService),
          ],
        );
        addTearDown(readyContainer.dispose);

        final readyState =
            await readyContainer.read(updatePrefetchProvider.notifier).checkAndPrefetch();
        expect(readyState.isReady, isTrue);
        expect(readyState.preparedApkPath, validApk.path);
        expect(downloadCalls, 0);
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });

    testWidgets(
        'UpdateDialog detects prepared APK, installs directly with 0 network downloads, and falls back if evicted',
        (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('ibetter_dialog_prepared_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));

      final store = _MemoryConfigStore(const UpdateConfig(repo: 'alice/ibetter'));
      final platform = _FakePlatform(cacheDir: tmpDir);
      const release = ReleaseInfo(
        tagName: 'v1.7.5',
        version: AppVersion(major: 1, minor: 7, patch: 5),
        title: '轻松打卡 v1.7.5',
        changelog: '1. 支持 Wi-Fi 后台预下载',
        apkUrl: 'https://example.com/ibetter-v1.7.5.apk',
        assetName: 'ibetter-v1.7.5.apk',
        assetSizeBytes: 2048,
      );
      final validApk = File('${tmpDir.path}/ibetter-v1.7.5.apk')
        ..writeAsBytesSync(_fakeApkBytes(2048));
      var downloadCalls = 0;

      final service = _StubUpdateService(
        platform: platform,
        checkResult: const UpdateCheckResult(
          status: UpdateCheckStatus.updateAvailable,
          currentVersion: AppVersion(major: 1, minor: 7, patch: 4, buildNumber: 15),
          release: release,
        ),
        downloadHandler: (rel, cfg, onProgress) async {
          downloadCalls++;
          validApk.writeAsBytesSync(_fakeApkBytes(2048));
          onProgress?.call(2048, 2048);
          return validApk.path;
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            updateConfigStoreProvider.overrideWithValue(store),
            updateServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: Builder(
              builder: (ctx) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () => showUpdateDialog(
                      ctx,
                      release: release,
                      currentVersion: const AppVersion(
                        major: 1,
                        minor: 7,
                        patch: 4,
                        buildNumber: 15,
                      ),
                    ),
                    child: const Text('打开弹窗'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Part 1: Opens dialog without preparedApkPath -> auto-detects cached APK on disk.
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('update_prepared_banner')), findsOneWidget);
      expect(find.textContaining('安装包已在后台下载并校验完成'), findsOneWidget);
      expect(find.text('立即安装更新'), findsOneWidget);

      await tester.tap(find.text('立即安装更新'));
      await tester.pumpAndSettle();

      expect(downloadCalls, 0);
      expect(platform.installedPaths, [validApk.path]);
      expect(find.text('重新拉起安装'), findsOneWidget);

      await tester.tap(find.text('关闭'));
      await tester.pumpAndSettle();

      // Part 2: Re-open while prepared, then simulate OS evicting the file before user taps install.
      await tester.tap(find.text('打开弹窗'));
      await tester.pumpAndSettle();
      expect(find.text('立即安装更新'), findsOneWidget);

      validApk.deleteSync();
      await tester.tap(find.text('立即安装更新'));
      await tester.pumpAndSettle();

      expect(downloadCalls, 1);
      expect(platform.installedPaths, [validApk.path, validApk.path]);
      expect(find.text('重新拉起安装'), findsOneWidget);
    });

    testWidgets('MorePage displays Wi-Fi prefetch switch and ready badge for zero-wait install',
        (tester) async {
      final tmpDir = Directory.systemTemp.createTempSync('ibetter_more_ready_');
      addTearDown(() => tmpDir.deleteSync(recursive: true));

      final store = _MemoryConfigStore(const UpdateConfig(repo: 'alice/ibetter'));
      final platform = _FakePlatform(cacheDir: tmpDir);
      const release = ReleaseInfo(
        tagName: 'v1.7.5',
        version: AppVersion(major: 1, minor: 7, patch: 5),
        title: '轻松打卡 v1.7.5',
        changelog: '后台已下好',
        apkUrl: 'https://example.com/ibetter-v1.7.5.apk',
        assetName: 'ibetter-v1.7.5.apk',
        assetSizeBytes: 4096,
      );
      final validApk = File('${tmpDir.path}/ibetter-v1.7.5.apk')
        ..writeAsBytesSync(_fakeApkBytes(4096));
      var downloadCalls = 0;

      final service = _StubUpdateService(
        platform: platform,
        checkResult: const UpdateCheckResult(
          status: UpdateCheckStatus.updateAvailable,
          currentVersion: AppVersion(major: 1, minor: 7, patch: 4, buildNumber: 15),
          release: release,
        ),
        downloadHandler: (_, _, _) async {
          downloadCalls++;
          return validApk.path;
        },
      );

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            updateConfigStoreProvider.overrideWithValue(store),
            updateServiceProvider.overrideWithValue(service),
          ],
          child: MaterialApp(
            theme: AppTheme.light(),
            home: const MorePage(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Trigger prefetch check -> detects cached valid APK -> transitions to ready.
      final container = ProviderScope.containerOf(tester.element(find.byType(MorePage)));
      await container.read(updatePrefetchProvider.notifier).checkAndPrefetch();
      await tester.pumpAndSettle();
      expect(service.checkCalls, 1);

      // Verify Wi-Fi prefetch toggle row exists and persists changes.
      await tester.scrollUntilVisible(find.byKey(const ValueKey('more_auto_prefetch_row')), 250);
      await tester.pumpAndSettle();
      expect(find.text('Wi-Fi 下后台预下载更新'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('more_auto_prefetch_row')));
      await tester.pumpAndSettle();
      expect((await store.load()).autoPrefetchOnWifi, isFalse);

      // Verify ready badge on check-update row and tap for zero-wait prepared dialog.
      await tester.ensureVisible(find.byKey(const ValueKey('more_check_update_row')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('more_update_ready_badge')), findsOneWidget);
      expect(find.text('v1.7.5 已就绪'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('more_check_update_row')));
      await tester.pumpAndSettle();

      // Opened directly without another checkForUpdate or downloadApk call.
      expect(service.checkCalls, 1);
      expect(downloadCalls, 0);
      expect(find.text('立即安装更新'), findsOneWidget);

      await tester.tap(find.text('立即安装更新'));
      await tester.pumpAndSettle();
      expect(downloadCalls, 0);
      expect(platform.installedPaths, [validApk.path]);
    });
  });
}
