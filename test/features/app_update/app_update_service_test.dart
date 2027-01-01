import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/app_update/app_update.dart';
import 'package:venera_plus/network/app_dio.dart';

import 'fixtures.dart';

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);

  final Future<ResponseBody> Function(RequestOptions) respond;
  final requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) {
    requests.add(options);
    return respond(options);
  }

  @override
  void close({bool force = false}) {}
}

class _FailedCleanupFile extends Fake implements File {
  _FailedCleanupFile(this.file, {required this.failExists});

  final File file;
  final bool failExists;
  bool cleanupFailed = false;

  @override
  String get path => file.path;

  @override
  Future<int> length() => file.length();

  @override
  Future<bool> exists() async {
    if (!failExists) return file.exists();
    cleanupFailed = true;
    throw FileSystemException('无法检查临时文件', path);
  }

  @override
  Future<File> delete({bool recursive = false}) async {
    cleanupFailed = true;
    throw FileSystemException('无法删除临时文件', path);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late Dio client;
  final bytes = utf8.encode('test installation package');
  const channel = MethodChannel('venera/app_update');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  AppReleaseAsset asset({int? size, String? digest}) => AppReleaseAsset(
    name: 'VeneraPlus-3.3.0-android-arm64-v8a.apk',
    url: 'https://example.com/update.apk',
    size: size ?? bytes.length,
    sha256: digest ?? sha256.convert(bytes).toString(),
  );

  AppUpdateService service(_Adapter adapter) {
    client.httpClientAdapter = adapter;
    return AppUpdateService(
      client: client,
      temporaryDirectory: () async => root,
    );
  }

  ResponseBody body(List<int> data) => ResponseBody.fromBytes(
    data,
    200,
    headers: {
      Headers.contentLengthHeader: ['${data.length}'],
    },
  );

  setUp(() {
    root = Directory.systemTemp.createTempSync('app-update-test-');
    client = Dio();
  });
  tearDown(() {
    client.close(force: true);
    messenger.setMockMethodCallHandler(channel, null);
    root.deleteSync(recursive: true);
  });

  test(
    'checks the proper release endpoint and propagates request failures',
    () async {
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString(
          jsonEncode(releaseJson('v3.3.0')),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        ),
      );
      final updater = service(adapter);
      expect(
        (await updater.check('3.2.0', includePrerelease: false))!.version,
        '3.3.0',
      );
      expect(adapter.requests.last.uri.path, endsWith('/releases/latest'));
      expect(await updater.check('3.3.0', includePrerelease: false), isNull);
      expect(
        (await updater.check('3.2.0-beta1', includePrerelease: true))!.version,
        '3.3.0',
      );
      expect(adapter.requests.last.uri.query, 'per_page=20');
      client.httpClientAdapter = _Adapter(
        (_) async => ResponseBody.fromString('Unavailable', 503),
      );
      await expectLater(
        updater.check('3.2.0', includePrerelease: false),
        throwsA(isA<DioException>()),
      );
    },
  );

  test('Gitee 按更新渠道选版，使用对应附件地址和字节数校验 APK', () async {
    const api = '/api/v5/repos/venera-works/Venera-Plus/releases';
    const page = 'https://gitee.com/venera-works/Venera-Plus/releases';
    const apk = 'VeneraPlus-3.3.0-android-arm64-v8a.apk';
    const installer = 'VeneraPlus-3.3.0-windows-installer.exe';
    const portable = 'VeneraPlus-3.3.0-windows-portable.zip';
    var truncated = true;
    final adapter = _Adapter((request) async {
      expect(request.uri.host, 'gitee.com');
      if (request.uri.path == api) {
        return ResponseBody.fromString(
          jsonEncode([
            {'id': 2, 'tag_name': 'v3.4.0-beta1', 'prerelease': true},
            {
              'id': 1,
              'tag_name': 'v3.3.0',
              'prerelease': false,
              'body': '  更新说明  ',
              'assets': [
                {'name': 'v3.3.0.zip'},
              ],
            },
          ]),
          200,
        );
      }
      if (request.uri.path == '$api/2/attach_files') {
        return ResponseBody.fromString('[]', 200);
      }
      if (request.uri.path == '$api/1/attach_files') {
        return ResponseBody.fromString(
          jsonEncode([
            for (final name in [apk, installer, portable])
              {
                'name': name,
                'browser_download_url': '$page/download/v3.3.0/$name',
                'size': bytes.length,
              },
            {
              'name': 'VeneraPlus-3.3.0-android.apk',
              'browser_download_url': 'https://example.org/other.apk',
              'size': bytes.length,
            },
          ]),
          200,
          headers: {
            Headers.contentTypeHeader: ['application/json'],
          },
        );
      }
      expect(request.uri.toString(), '$page/download/v3.3.0/$apk');
      return body(truncated ? bytes.sublist(1) : bytes);
    });
    final updater = service(adapter);
    Future<AppRelease?> check(String version, {bool beta = false}) =>
        updater.check(
          version,
          includePrerelease: beta,
          downloadChannel: AppDownloadChannel.gitee,
        );
    expect(await check('3.3.0'), isNull);
    expect(adapter.requests, hasLength(1));
    final release = (await check('3.2.0'))!;
    expect(release.pageUrl, '$page/tag/v3.3.0');
    expect(release.notes, '更新说明');
    expect(release.assets, hasLength(3));
    expect(
      release.windowsAsset(portable: false)!.url,
      '$page/download/v3.3.0/$installer',
    );
    expect(
      release.windowsAsset(portable: true)!.url,
      '$page/download/v3.3.0/$portable',
    );
    final asset = release.androidAssetFor(['arm64-v8a'])!;
    expect(asset.size, bytes.length);
    Future<File> download() => updater.downloadApk(
      asset,
      cancelToken: CancelToken(),
      onProgress: (_, _) {},
    );
    await expectLater(download(), throwsFormatException);
    truncated = false;
    expect(await (await download()).readAsBytes(), bytes);
    final beta = (await check('3.3.0', beta: true))!;
    expect(beta.tag, 'v3.4.0-beta1');
    expect(beta.assets, isEmpty);
    expect(beta.pageUrl, '$page/tag/v3.4.0-beta1');
  });

  test('Gitee 限流不回退到 GitHub，也不触发 GitHub 网页降级', () async {
    final adapter = _Adapter((request) async {
      if (request.uri.host == 'gitee.com') {
        return ResponseBody.fromString('Too Many Requests', 429);
      }
      return ResponseBody.fromString(jsonEncode(releaseJson('v3.3.0')), 200);
    });
    final updater = service(adapter);
    await expectLater(
      updater.check(
        '3.2.0',
        includePrerelease: false,
        downloadChannel: AppDownloadChannel.gitee,
      ),
      throwsA(isA<DioException>()),
    );
    expect(adapter.requests, hasLength(1));
    expect(
      (await updater.check('3.2.0', includePrerelease: false))!.tag,
      'v3.3.0',
    );
    expect(adapter.requests.last.uri.host, 'api.github.com');
  });

  test('更新渠道独立于安装版本，切回稳定版不会降级', () async {
    var stableTag = 'v3.3.0';
    final adapter = _Adapter(
      (request) async => ResponseBody.fromString(
        jsonEncode(
          request.uri.path.endsWith('/latest')
              ? releaseJson(stableTag)
              : [
                  releaseJson(stableTag),
                  releaseJson('v3.4.0-beta1', prerelease: true),
                ],
        ),
        200,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      ),
    );
    final updater = service(adapter);
    for (final installed in ['3.2.0', '3.2.0-beta1']) {
      expect(
        (await updater.check(installed, includePrerelease: false))!.version,
        '3.3.0',
      );
      expect(
        (await updater.check(installed, includePrerelease: true))!.version,
        '3.4.0-beta1',
      );
    }
    expect(
      await updater.check('3.4.0-beta1', includePrerelease: false),
      isNull,
    );
    stableTag = 'v3.4.0';
    for (final includePrerelease in [false, true]) {
      expect(
        (await updater.check(
          '3.4.0-beta1',
          includePrerelease: includePrerelease,
        ))!.version,
        '3.4.0',
      );
    }
  });

  test(
    'startup removes installed APKs while keeping newer downloads and other files',
    () async {
      final updater = service(_Adapter((_) async => body(bytes)));
      final directory = Directory('${root.path}/app_updates')..createSync();
      final removed = [
        'VeneraPlus-3.2.0-android-arm64-v8a.apk',
        'VeneraPlus-3.3.0-rc.2-android-arm64-v8a.apk',
        'VeneraPlus-3.3.0-android-arm64-v8a.apk',
        'VeneraPlus-3.3.0-android.apk',
      ];
      final retained = [
        'VeneraPlus-3.4.0-android-arm64-v8a.apk',
        'VeneraPlus-3.4.0-beta1-android-arm64-v8a.apk',
        'VeneraPlus-3.3.0-android-arm64-v8a.apk.part',
        'other.apk',
      ];
      for (final name in [...removed, ...retained]) {
        File('${directory.path}/$name').writeAsBytesSync(bytes);
      }
      final outside = File('${root.path}/VeneraPlus-3.3.0-android.apk')
        ..writeAsBytesSync(bytes);
      final nested = Directory('${directory.path}/nested')..createSync();
      final nestedApk = File('${nested.path}/VeneraPlus-3.3.0-android.apk')
        ..writeAsBytesSync(bytes);

      await updater.cleanupInstalledApks('3.3.0');

      for (final name in removed) {
        expect(File('${directory.path}/$name').existsSync(), isFalse);
      }
      for (final name in retained) {
        expect(File('${directory.path}/$name').readAsBytesSync(), bytes);
      }
      expect(outside.readAsBytesSync(), bytes);
      expect(nestedApk.readAsBytesSync(), bytes);
    },
  );

  test(
    'prerelease startup preserves later prereleases and stable APKs',
    () async {
      final updater = service(_Adapter((_) async => body(bytes)));
      final directory = Directory('${root.path}/app_updates')..createSync();
      final removed = ['3.2.0', '3.3.0-rc.1', '3.3.0-rc.2'];
      final retained = ['3.3.0-rc.3', '3.3.0'];
      File file(String version) =>
          File('${directory.path}/VeneraPlus-$version-android-x86_64.apk');
      for (final version in [...removed, ...retained]) {
        file(version).writeAsBytesSync(bytes);
      }

      await updater.cleanupInstalledApks('3.3.0-rc.2+33');

      for (final version in removed) {
        expect(file(version).existsSync(), isFalse);
      }
      for (final version in retained) {
        expect(file(version).readAsBytesSync(), bytes);
      }
    },
  );

  test(
    'startup does not create an update cache when there are no APKs',
    () async {
      final updater = service(_Adapter((_) async => body(bytes)));
      await updater.cleanupInstalledApks('3.3.0');
      expect(root.listSync(), isEmpty);
    },
  );

  test('APK remains reusable until the installed version starts', () async {
    messenger.setMockMethodCallHandler(channel, (call) async => null);
    final adapter = _Adapter((_) async => body(bytes));
    final updater = service(adapter);
    Future<File> download() => updater.downloadApk(
      asset(),
      cancelToken: CancelToken(),
      onProgress: (_, _) {},
    );
    final file = await download();

    await updater.installApk(file);
    expect(file.readAsBytesSync(), bytes);
    await updater.cleanupInstalledApks('3.2.0');
    expect((await download()).path, file.path);
    expect(adapter.requests, hasLength(1));

    await updater.cleanupInstalledApks('3.3.0');
    expect(file.existsSync(), isFalse);
  });

  test(
    'validates streamed APKs, reuses completed downloads and replaces corrupt cache',
    () async {
      final adapter = _Adapter((_) async => body(bytes));
      final updater = service(adapter);
      final progress = <(int, int)>[];
      Future<File> download() => updater.downloadApk(
        asset(),
        cancelToken: CancelToken(),
        onProgress: (received, total) => progress.add((received, total)),
      );
      final files = await Future.wait([download(), download()]);
      final file = files.first;
      expect(files.last.path, file.path);
      expect(await file.readAsBytes(), bytes);
      expect(file.parent.path, endsWith('app_updates'));
      expect(File('${file.path}.part').existsSync(), isFalse);
      expect(progress.last, (bytes.length, bytes.length));
      expect((await download()).path, file.path);
      expect(adapter.requests, hasLength(1));
      await file.writeAsBytes(List.filled(bytes.length, 0));
      await download();
      expect(await file.readAsBytes(), bytes);
      expect(adapter.requests, hasLength(2));
    },
  );

  for (final status in [403, 429]) {
    test(
      'API $status rate limits use public releases and retain verified APK downloads',
      () async {
        final adapter = _Adapter((request) async {
          if (request.uri.host == 'api.github.com') {
            return ResponseBody.fromString(
              '{"message":"API rate limit exceeded"}',
              status,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
                'x-ratelimit-remaining': ['0'],
                'x-ratelimit-reset': [
                  '${DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch ~/ 1000}',
                ],
              },
            );
          }
          if (request.uri.path.endsWith('/releases')) {
            expect(request.headers['Accept'], 'text/html');
            return ResponseBody.fromString(
              releasePageHtml('v3.3.0') +
                  releasePageHtml('v3.4.0-beta1', prerelease: true),
              200,
            );
          }
          if (request.uri.path.contains('/expanded_assets/')) {
            expect(request.uri.path, endsWith('/v3.4.0-beta1'));
            return ResponseBody.fromString(
              releaseAssetsHtml(
                'v3.4.0-beta1',
                sha256.convert(bytes).toString(),
              ),
              200,
            );
          }
          expect(
            request.uri.path,
            contains('/releases/download/v3.4.0-beta1/'),
          );
          return body(bytes);
        });
        final updater = service(adapter);
        final release = (await updater.check(
          '3.2.0',
          includePrerelease: true,
        ))!;
        expect(release.tag, 'v3.4.0-beta1');
        expect(release.notes, contains('## Important changes'));
        expect(release.notes, contains('**Read before updating**'));
        expect(
          release.notes,
          contains(
            '[Details](https://github.com/Venera-Works/Venera-Plus/issues/1)',
          ),
        );
        expect(
          release.notes,
          contains('```\nfirst line\n  second line <code>\n```'),
        );
        final apk = release.androidAssetFor(['arm64-v8a'])!;
        expect(apk.size, isNull);
        expect(release.assets, hasLength(1));
        expect(apk.sha256, sha256.convert(bytes).toString());
        final progress = <int>[];
        final file = await updater.downloadApk(
          apk,
          cancelToken: CancelToken(),
          onProgress: (_, total) => progress.add(total),
        );
        expect(await file.readAsBytes(), bytes);
        expect(progress.last, bytes.length);
        expect(
          await updater.check('3.4.0-beta1', includePrerelease: true),
          isNull,
        );
        expect(
          adapter.requests.where(
            (request) => request.uri.host == 'api.github.com',
          ),
          hasLength(1),
        );
        expect(
          adapter.requests.where(
            (request) => request.uri.path.contains('/expanded_assets/'),
          ),
          hasLength(1),
        );
      },
    );
  }

  test(
    'stable users use the public latest release when the API is limited',
    () async {
      final adapter = _Adapter((request) async {
        if (request.uri.host == 'api.github.com') {
          return ResponseBody.fromString('API rate limit exceeded', 403);
        }
        if (request.uri.path.endsWith('/latest')) {
          return ResponseBody.fromString(
            releasePageHtml('v3.3.0', section: false),
            200,
          );
        }
        expect(request.uri.path, endsWith('/expanded_assets/v3.3.0'));
        return ResponseBody.fromString(
          releaseAssetsHtml('v3.3.0', sha256.convert(bytes).toString()),
          200,
        );
      });
      final release = (await service(
        adapter,
      ).check('3.2.0-beta1', includePrerelease: false))!;
      expect(release.version, '3.3.0');
      expect(release.pageUrl, endsWith('/releases/tag/v3.3.0'));
      expect(adapter.requests[1].uri.path, endsWith('/releases/latest'));
    },
  );

  test(
    'unrelated forbidden responses propagate without claiming a rate limit',
    () async {
      final adapter = _Adapter(
        (_) async => ResponseBody.fromString('Access denied', 403),
      );
      await expectLater(
        service(adapter).check('3.2.0', includePrerelease: false),
        throwsA(isA<DioException>()),
      );
      expect(adapter.requests, hasLength(1));
    },
  );

  test(
    'an invalid fallback page fails rather than reporting no update',
    () async {
      final adapter = _Adapter(
        (request) async => request.uri.host == 'api.github.com'
            ? ResponseBody.fromString('API rate limit exceeded', 403)
            : ResponseBody.fromString(
                '<html><body>Access denied</body></html>',
                200,
              ),
      );
      await expectLater(
        service(adapter).check('3.2.0', includePrerelease: false),
        throwsFormatException,
      );
    },
  );

  test('size and digest failures discard partial APKs', () async {
    final updater = service(_Adapter((_) async => body(bytes)));
    for (final invalid in [
      asset(size: bytes.length + 1),
      asset(digest: '0' * 64),
      AppReleaseAsset(
        name: asset().name,
        url: asset().url,
        size: null,
        sha256: '0' * 64,
      ),
    ]) {
      await expectLater(
        updater.downloadApk(
          invalid,
          cancelToken: CancelToken(),
          onProgress: (_, _) {},
        ),
        throwsFormatException,
      );
      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
    }
  });

  test(
    'canceling an active download leaves no installable or partial APK',
    () async {
      final requested = Completer<void>();
      final stream = StreamController<Uint8List>();
      final adapter = _Adapter((_) async {
        requested.complete();
        return ResponseBody(
          stream.stream,
          200,
          headers: {
            Headers.contentLengthHeader: ['${bytes.length}'],
          },
        );
      });
      final updater = service(adapter);
      final cancel = CancelToken();
      final download = updater.downloadApk(
        asset(),
        cancelToken: cancel,
        onProgress: (_, _) {},
      );
      final expectation = expectLater(
        download,
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      await requested.future;
      await pumpEventQueue();
      cancel.cancel('User canceled');
      await expectation;
      await stream.close();
      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
    },
  );

  for (final cancel in [false, true]) {
    test('清理临时文件失败仍保留${cancel ? '取消下载' : '安装包校验失败'}异常', () async {
      final token = CancelToken();
      final updater = service(
        _Adapter((_) async {
          if (cancel) token.cancel('取消下载');
          return body(bytes);
        }),
      );
      final io = Zone.current;
      _FailedCleanupFile? partial;
      final download = IOOverrides.runZoned(
        () => updater.downloadApk(
          asset(size: bytes.length + 1),
          cancelToken: token,
          onProgress: (_, _) {},
        ),
        createFile: (path) {
          final file = io.run(() => File(path));
          // 只拦截更新服务持有的文件，Dio 仍向真实路径写入。
          if (!path.endsWith('.part') || partial != null) return file;
          return partial = _FailedCleanupFile(file, failExists: cancel);
        },
      );
      await expectLater(
        download,
        cancel
            ? throwsA(
                isA<DioException>().having(
                  (error) => error.type,
                  'type',
                  DioExceptionType.cancel,
                ),
              )
            : throwsFormatException,
      );
      expect(partial?.cleanupFailed, isTrue);
      expect(
        root.listSync(recursive: true).where((e) => e.path.endsWith('.apk')),
        isEmpty,
      );
    });
  }

  test('uses native ABI, permission and installation methods', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'supportedAbis' => ['arm64-v8a', 'armeabi-v7a'],
        'requestInstallPermission' => false,
        _ => null,
      };
    });
    final updater = service(_Adapter((_) async => body(bytes)));
    expect(await updater.supportedAbis(), ['arm64-v8a', 'armeabi-v7a']);
    expect(await updater.requestInstallPermission(), isFalse);
    final file = File('${root.path}/update.apk');
    await updater.installApk(file);
    expect(calls.map((call) => call.method), [
      'supportedAbis',
      'requestInstallPermission',
      'install',
    ]);
    expect(calls.last.arguments, file.path);
  });
}
