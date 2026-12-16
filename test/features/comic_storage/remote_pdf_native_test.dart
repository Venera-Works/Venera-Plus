import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:pdfrx/pdfrx.dart';
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final modulePath = _existingPdfiumModule();
  final folder = Platform.environment['VENERA_PDF_SAMPLES'];
  if (folder != null && folder.isNotEmpty && modulePath == null) {
    fail('指定了外部样本目录，但找不到本机 PDFium 动态库');
  }

  group(
    'remote PDF with native PDFium',
    () {
      late Directory cacheDirectory;
      late _PdfFixture fixture;
      String? previousModulePath;
      String? previousCachePath;

      setUpAll(() {
        previousModulePath = Pdfrx.pdfiumModulePath;
        previousCachePath = Pdfrx.cacheDirectoryPath;
        cacheDirectory = Directory.systemTemp.createTempSync(
          'venera-remote-pdf-native-',
        );
        Pdfrx.pdfiumModulePath = modulePath;
        Pdfrx.cacheDirectoryPath = cacheDirectory.path;
        fixture = _pdfFixture();
      });

      tearDownAll(() {
        Pdfrx.pdfiumModulePath = previousModulePath;
        Pdfrx.cacheDirectoryPath = previousCachePath;
        cacheDirectory.deleteSync(recursive: true);
      });

      test(
        'reads bookmarks and renders the actual differently sized second page',
        () async {
          final reader = _RangeReader(fixture.bytes);
          final index = await RemotePdfReader.inspect(
            size: fixture.bytes.length,
            read: reader.read,
            sourceName: 'Native comic.pdf',
          );

          expect(index.pageCount, 3);
          expect(index.metadata!.title, 'Native comic');
          expect(index.metadata!.chapters!.map((chapter) => chapter.toJson()), [
            {'title': 'Opening', 'start': 1, 'end': 1},
            {'title': 'Second chapter', 'start': 2, 'end': 3},
          ]);

          final jpeg = await RemotePdfReader.renderPage(
            size: fixture.bytes.length,
            read: reader.read,
            sourceName: 'Native comic.pdf',
            pageNumber: 2,
            expectedPageCount: index.pageCount,
          );
          expect(jpeg.take(2), [0xff, 0xd8]);
          final rendered = image.decodeJpg(jpeg)!;
          // Page 1 is 100 x 100 pt. Page 2 is 240 x 120 pt: placeholders
          // copied from page 1 must not determine the second page's dimensions.
          expect(rendered.width, 720);
          expect(rendered.height, 360);
          final yellow = rendered.getPixel(180, 180);
          expect(yellow.r, greaterThan(240));
          expect(yellow.g, greaterThan(240));
          expect(yellow.b, lessThan(15));
          final blue = rendered.getPixel(540, 180);
          expect(blue.r, lessThan(15));
          expect(blue.g, lessThan(15));
          expect(blue.b, greaterThan(240));
        },
        timeout: const Timeout(Duration(seconds: 45)),
      );

      test(
        'uses bounded ranges without fetching an unselected page image',
        () async {
          final reader = _RangeReader(fixture.bytes);
          await RemotePdfReader.inspect(
            size: fixture.bytes.length,
            read: reader.read,
            sourceName: 'Native comic.pdf',
          );
          _expectBoundedReads(reader.calls, fixture);
          reader.calls.clear();

          final jpeg = await RemotePdfReader.renderPage(
            size: fixture.bytes.length,
            read: reader.read,
            sourceName: 'Native comic.pdf',
            pageNumber: 2,
            expectedPageCount: 3,
          );
          expect(jpeg.take(2), [0xff, 0xd8]);
          _expectBoundedReads(reader.calls, fixture);
        },
        timeout: const Timeout(Duration(seconds: 45)),
      );

      test(
        'loads missing page ranges concurrently and renders their complete contents',
        () async {
          var active = 0;
          var peak = 0;
          Future<Uint8List> read(int offset, int length) async {
            active++;
            if (active > peak) peak = active;
            try {
              await Future<void>.delayed(Duration.zero);
              return Uint8List.sublistView(
                fixture.bytes,
                offset,
                offset + length,
              );
            } finally {
              active--;
            }
          }

          final jpeg = await RemotePdfReader.renderPage(
            size: fixture.bytes.length,
            read: read,
            sourceName: 'Native comic.pdf',
            pageNumber: 3,
          );
          expect(peak, inInclusiveRange(2, 4));
          final rendered = image.decodeJpg(jpeg)!;
          final gray = rendered.getPixel(
            rendered.width ~/ 2,
            rendered.height ~/ 2,
          );
          expect(gray.r, closeTo(128, 2));
          expect(gray.g, closeTo(128, 2));
          expect(gray.b, closeTo(128, 2));
        },
        timeout: const Timeout(Duration(seconds: 45)),
      );

      test(
        'survives stream read errors, cancellation and short responses',
        () async {
          for (final fault in ['network', 'cancel', 'short response']) {
            final token = CancelToken();
            final error = StateError('Remote page stream failed');
            final originalStack = StackTrace.current;
            Future<Uint8List> read(int offset, int length) async {
              final (payloadOffset, payloadLength) = fixture.unusedPagePayload;
              if (offset > payloadOffset + 256 * 1024 &&
                  offset < payloadOffset + payloadLength) {
                if (fault == 'network') {
                  Error.throwWithStackTrace(error, originalStack);
                }
                if (fault == 'cancel') token.cancel('Reader closed');
                if (fault == 'short response') {
                  return Uint8List.sublistView(
                    fixture.bytes,
                    offset,
                    offset + length - 1,
                  );
                }
              }
              return Uint8List.sublistView(
                fixture.bytes,
                offset,
                offset + length,
              );
            }

            final request = RemotePdfReader.renderPage(
              size: fixture.bytes.length,
              read: read,
              sourceName: 'Native comic.pdf',
              pageNumber: 3,
              cancelToken: token,
            );
            if (fault == 'network') {
              try {
                await request;
                fail('The failed Range request must reach the caller');
              } catch (failure, stack) {
                expect(failure, same(error));
                expect(stack.toString(), originalStack.toString());
              }
            } else {
              await expectLater(
                request,
                throwsA(
                  fault == 'cancel'
                      ? isA<DioException>().having(
                          (error) => error.type,
                          'type',
                          DioExceptionType.cancel,
                        )
                      : isA<FormatException>(),
                ),
              );
            }
          }

          // The same PDFium worker remains usable after all failed operations.
          final jpeg = await RemotePdfReader.renderPage(
            size: fixture.bytes.length,
            read: _RangeReader(fixture.bytes).read,
            sourceName: 'Native comic.pdf',
            pageNumber: 2,
          );
          final rendered = image.decodeJpg(jpeg)!;
          expect((rendered.width, rendered.height), (720, 360));
          expect(rendered.getPixel(540, 180).b, greaterThan(240));
        },
        timeout: const Timeout(Duration(seconds: 45)),
      );
      for (final linear in [false, true]) {
        test(
          linear ? '线性化提示要求整件时按需读取' : '多层页树提示停滞时按需读取',
          () async {
            final bytes = _pagedFixture(linear: linear);
            final file = await File(
              '${cacheDirectory.path}/pages-$linear.pdf',
            ).writeAsBytes(bytes);
            final boundary = linear ? 3 : 6;
            // 禁用兼容读取时必须命中下载任务使用的补齐信号。
            await expectLater(
              RemotePdfReader.renderPage(
                size: bytes.length,
                read: _RangeReader(bytes).read,
                sourceName: file.path,
                pageNumber: boundary,
                allowRandomAccess: false,
              ),
              throwsA(isA<RemotePdfFullDownloadRequired>()),
            );
            for (final number in [boundary - 1, boundary, 8, 10]) {
              final calls = await _comparePage(file, number, 10);
              if (number >= boundary) {
                expect(calls.any((item) => item.$2 == 4096), isTrue);
              }
            }
          },
          timeout: const Timeout(Duration(seconds: 45)),
        );
      }

      test(
        '同账号冷却探针可先渲染另一本书，挂起的缺段取消后允许迟到响应和重开',
        () async {
          const deadline = Duration(seconds: 10);
          final bytes = _pagedFixture(linear: false);
          final token = CancelToken();
          final queued = Completer<void>();
          final started = Completer<void>();
          final release = Completer<void>();
          final delivered = Completer<void>();
          var now = DateTime.utc(2026, 1, 1);
          final scheduler = RemoteReadScheduler(
            minInterval: Duration.zero,
            now: () => now,
          );
          await scheduler.defer(retryAfter: '1');
          expect(scheduler.cooldownUntil, isNotNull);
          now = now.add(const Duration(seconds: 2));
          final reference = await File(
            '${cacheDirectory.path}/reopen.pdf',
          ).writeAsBytes(bytes);
          final expected = await RemotePdfReader.renderPage(
            sourceName: 'nested.pdf',
            size: bytes.length,
            pageNumber: 6,
            localPath: reference.path,
            read: (_, _) async => fail('本地对照不应请求分段'),
          );
          addTearDown(() {
            if (!token.isCancelled) token.cancel();
            if (!queued.isCompleted) queued.complete();
            if (!release.isCompleted) release.complete();
          });
          final probeStarted = Completer<void>();
          // 同账号首个请求持有冷却探针，模拟顺序下载过程中用已到达的字节生成预览。
          final probe = scheduler.run(() async {
            probeStarted.complete();
            await queued.future.timeout(deadline);
            final page = await RemotePdfReader.renderPage(
              size: fixture.bytes.length,
              read: _RangeReader(fixture.bytes).read,
              sourceName: 'other.pdf',
              pageNumber: 2,
            );
            expect(started.isCompleted, isFalse, reason: '探针结束前不应放行下一次网络请求');
            return page;
          });
          await probeStarted.future.timeout(deadline);
          final reader = _RangeReader(bytes);
          Future<Uint8List> read(int offset, int length) async {
            // 首尾窗口视作已缓存，只有兼容缺块需要调度网络。底层故意不响应取消。
            if (length != 4096 || queued.isCompleted) {
              return reader.read(offset, length);
            }
            queued.complete();
            final result = await scheduler.run(() async {
              started.complete();
              await release.future.timeout(deadline);
              return reader.read(offset, length);
            });
            delivered.complete();
            return result;
          }

          final pending = RemotePdfReader.renderPage(
            size: bytes.length,
            read: read,
            sourceName: 'nested.pdf',
            pageNumber: 6,
            expectedPageCount: 10,
            cancelToken: token,
          );
          final cancelled = expectLater(
            pending,
            throwsA(
              isA<DioException>().having(
                (error) => error.type,
                'type',
                DioExceptionType.cancel,
              ),
            ),
          );
          final other = image.decodeJpg(await probe.timeout(deadline))!;
          expect((other.width, other.height), (720, 360));
          expect(other.getPixel(180, 180).r, greaterThan(240));
          expect(other.getPixel(540, 180).b, greaterThan(240));
          await started.future.timeout(deadline);
          token.cancel('关闭等待中的书');
          await cancelled.timeout(const Duration(seconds: 3));
          expect(delivered.isCompleted, isFalse);
          release.complete();
          await delivered.future.timeout(deadline);
          final reopened = await RemotePdfReader.renderPage(
            size: bytes.length,
            read: reader.read,
            sourceName: 'nested.pdf',
            pageNumber: 6,
            expectedPageCount: 10,
          ).timeout(deadline);
          expect(reopened, orderedEquals(expected));
        },
        timeout: const Timeout(Duration(seconds: 45)),
      );

      test('兼容页冷热缓存只统计底层读取，重复打开不重复取段', () async {
        final bytes = _pagedFixture(linear: true);
        final cache = RemoteRangeCache();
        final network = _RangeReader(bytes);
        Future<Uint8List> render() => RemotePdfReader.renderPage(
          size: bytes.length,
          sourceName: 'cached.pdf',
          pageNumber: 10,
          read: (offset, length) => cache.read(
            'book-v1',
            offset,
            length,
            load: (_, _) => network.read(offset, length),
          ),
        );
        final cold = await render();
        final coldBytes = network.calls.fold(0, (sum, call) => sum + call.$2);
        expect(coldBytes, inInclusiveRange(1, bytes.length ~/ 2));
        expect(network.calls.any((call) => call.$2 == 4096), isTrue);
        network.calls.clear();
        final warm = await render();
        expect(network.calls, isEmpty, reason: '冷读 $coldBytes 字节，热读应为 0 字节');
        expect(warm, orderedEquals(cold));
        final saf = _RangeReader(bytes);
        final local = await RemotePdfReader.renderPage(
          size: bytes.length,
          sourceName: 'cached.pdf',
          pageNumber: 10,
          localPath: 'android://test/cached.pdf',
          read: saf.read,
        );
        expect(local, orderedEquals(cold));
        expect(saf.calls.fold(0, (sum, call) => sum + call.$2), coldBytes);
      });

      test('中间窗口是整本最后的缺口时远端拒绝补齐，本地 SAF 可读同一页', () async {
        final bytes = _pagedFixture(linear: false, fillMiddle: true);
        final remote = _RangeReader(bytes);
        await expectLater(
          RemotePdfReader.renderPage(
            size: bytes.length,
            read: remote.read,
            sourceName: 'middle.pdf',
            pageNumber: 6,
          ),
          throwsA(isA<RemotePdfFullDownloadRequired>()),
        );
        final fetched = remote.calls.fold(0, (sum, call) => sum + call.$2);
        expect(fetched, inInclusiveRange(1, bytes.length - 1));
        final saf = _RangeReader(bytes);
        final actual = await RemotePdfReader.renderPage(
          size: bytes.length,
          read: saf.read,
          sourceName: 'middle.pdf',
          localPath: 'android://test/middle.pdf',
          pageNumber: 6,
        );
        expect(saf.calls.fold(0, (sum, call) => sum + call.$2), bytes.length);
        expect(
          saf.calls.map((call) => call.$2),
          everyElement(lessThanOrEqualTo(2 * 1024 * 1024)),
        );
        final file = await File(
          '${cacheDirectory.path}/middle.pdf',
        ).writeAsBytes(bytes);
        final expected = await RemotePdfReader.renderPage(
          size: bytes.length,
          sourceName: 'middle.pdf',
          pageNumber: 6,
          localPath: file.path,
          read: (_, _) async => fail('原生路径不应触发分段读取'),
        );
        expect(actual, orderedEquals(expected));
        final center = image.decodeJpg(actual)!.getPixel(100, 100);
        expect(center.r, closeTo(128, 4));
        expect(center.b, closeTo(179, 4));
      });

      test('随机读取出错、短读或取消时丢弃页面并保留真实错误', () async {
        final bytes = _pagedFixture(linear: false);
        for (final fault in ['cancel', 'error', 'short']) {
          final token = CancelToken();
          final error = StateError('Range failed');
          final originalStack = StackTrace.current;
          var failures = 0;
          final request = RemotePdfReader.renderPage(
            size: bytes.length,
            sourceName: 'nested.pdf',
            pageNumber: 6,
            cancelToken: token,
            read: (offset, length) async {
              if (length == 4096) {
                failures++;
                if (fault == 'cancel') token.cancel('Closed');
                if (fault == 'error') {
                  Error.throwWithStackTrace(error, originalStack);
                }
                if (fault == 'short') length--;
              }
              return Uint8List.sublistView(bytes, offset, offset + length);
            },
          );
          if (fault == 'error') {
            try {
              await request;
              fail('读取失败时不应返回占位图');
            } catch (actual, stack) {
              expect(actual, same(error));
              expect(stack.toString(), originalStack.toString());
            }
          } else {
            await expectLater(
              request,
              throwsA(
                fault == 'cancel'
                    ? isA<DioException>().having(
                        (e) => e.type,
                        'type',
                        DioExceptionType.cancel,
                      )
                    : isA<FormatException>(),
              ),
            );
          }
          expect(failures, 1);
        }
        expect(
          await RemotePdfReader.renderPage(
            size: bytes.length,
            read: _RangeReader(bytes).read,
            sourceName: 'nested.pdf',
            pageNumber: 6,
          ),
          isNotEmpty,
        );
      });

      if (folder != null && folder.isNotEmpty) {
        test('外部 PDF 离线分段与完整原件逐页对照', () async {
          final files = Directory(folder).listSync().whereType<File>().where(
            (file) => file.path.toLowerCase().endsWith('.pdf'),
          );
          final counts = <int>[];
          for (final file in files) {
            final index = await RemotePdfReader.inspect(
              size: await file.length(),
              read: (_, _) async => throw StateError('原件应走本地路径'),
              sourceName: 'sample.pdf',
              localPath: file.path,
            );
            final count = index.pageCount;
            counts.add(count);
            for (final number in [2, 3, 5, 6, count ~/ 2, count]) {
              await _comparePage(file, number, count);
            }
          }
          expect(counts, unorderedEquals([249, 303]));
        }, timeout: const Timeout(Duration(minutes: 6)));
      }
    },
    skip: modulePath == null
        ? 'No existing native PDFium library is available on this platform.'
        : false,
  );
}

String? _existingPdfiumModule() {
  final library = Platform.isWindows
      ? 'pdfium.dll'
      : Platform.isLinux
      ? 'libpdfium.so'
      : Platform.isMacOS
      ? 'libpdfium.dylib'
      : null;
  if (library == null) return null;
  final candidates = [
    'build/native_assets/${Platform.operatingSystem}/$library',
    if (Platform.isWindows)
      '.dart_tool/hooks_runner/shared/pdfium_dart/build/chromium_7811/win-x64/pdfium.dll',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (file.existsSync()) return file.absolute.path;
  }
  return null;
}

void _expectBoundedReads(List<(int, int)> calls, _PdfFixture fixture) {
  expect(calls, isNotEmpty);
  expect(calls.any((call) => call.$1 > 0), isTrue);
  for (final (offset, length) in calls) {
    expect(offset, greaterThanOrEqualTo(0));
    expect(length, inInclusiveRange(1, 2 * 1024 * 1024));
    expect(offset + length, lessThanOrEqualTo(fixture.bytes.length));
    expect((offset, length), isNot((0, fixture.bytes.length)));
    final (unusedOffset, unusedLength) = fixture.unusedPagePayload;
    expect(
      offset < unusedOffset + unusedLength && offset + length > unusedOffset,
      isFalse,
      reason: 'Range ($offset, $length) fetched page 3 image bytes',
    );
  }
}

class _RangeReader {
  _RangeReader(this.bytes);

  final Uint8List bytes;
  final calls = <(int, int)>[];

  Future<Uint8List> read(int offset, int length) async {
    calls.add((offset, length));
    return Uint8List.sublistView(bytes, offset, offset + length);
  }
}

class _PdfFixture {
  const _PdfFixture(this.bytes, this.unusedPagePayload);

  final Uint8List bytes;
  final (int, int) unusedPagePayload;
}

_PdfFixture _pdfFixture() {
  final output = BytesBuilder(copy: false);
  final offsets = List<int>.filled(13, 0);

  void text(String value) => output.add(ascii.encode(value));

  void object(int id, String body) {
    offsets[id] = output.length;
    text('$id 0 obj\n$body\nendobj\n');
  }

  (int, int) stream(int id, String dictionary, Uint8List bytes) {
    offsets[id] = output.length;
    text('$id 0 obj\n<< $dictionary /Length ${bytes.length} >>\nstream\n');
    final offset = output.length;
    output.add(bytes);
    text('\nendstream\nendobj\n');
    return (offset, bytes.length);
  }

  text('%PDF-1.7\n');
  output.add([0x25, 0xe2, 0xe3, 0xcf, 0xd3, 0x0a]);
  object(1, '<< /Type /Catalog /Pages 2 0 R /Outlines 9 0 R >>');
  object(2, '<< /Type /Pages /Kids [3 0 R 4 0 R 5 0 R] /Count 3 >>');
  object(
    3,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] '
    '/Resources << >> /Contents 6 0 R >>',
  );
  object(
    4,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 240 120] '
    '/Resources << >> /Contents 7 0 R >>',
  );
  object(
    5,
    '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 256 256] '
    '/Resources << /XObject << /Unused 8 0 R >> >> /Contents 11 0 R >>',
  );
  stream(
    6,
    '',
    Uint8List.fromList(ascii.encode('q 1 0 0 rg 0 0 100 100 re f Q')),
  );
  stream(
    7,
    '',
    Uint8List.fromList(
      ascii.encode('q 0 0 1 rg 0 0 240 120 re f 1 1 0 rg 0 0 120 120 re f Q'),
    ),
  );
  object(9, '<< /Type /Outlines /First 10 0 R /Last 12 0 R /Count 2 >>');
  object(
    10,
    '<< /Title (Opening) /Parent 9 0 R /Next 12 0 R /Dest [3 0 R /Fit] >>',
  );
  object(
    12,
    '<< /Title (Second chapter) /Parent 9 0 R /Prev 10 0 R '
    '/Dest [4 0 R /Fit] >>',
  );
  stream(
    11,
    '',
    Uint8List.fromList(ascii.encode('q 256 0 0 256 0 0 cm /Unused Do Q')),
  );

  // Keep the unused image away from both document structures and the trailer.
  // The fixture's xref offsets let PDFium seek across these gaps directly.
  final padding = Uint8List(2 * 1024 * 1024)
    ..fillRange(0, 2 * 1024 * 1024, 0x20);
  output.add(padding);
  final unusedImage = Uint8List(1024 * 2048 * 3)
    ..fillRange(0, 1024 * 2048 * 3, 0x80);
  final unusedPayload = stream(
    8,
    '/Type /XObject /Subtype /Image /Width 1024 /Height 2048 '
    '/ColorSpace /DeviceRGB /BitsPerComponent 8',
    unusedImage,
  );
  output.add(padding);
  final xrefOffset = output.length;
  text('xref\n0 13\n0000000000 65535 f \n');
  for (var id = 1; id < offsets.length; id++) {
    text('${offsets[id].toString().padLeft(10, '0')} 00000 n \n');
  }
  text('trailer\n<< /Size 13 /Root 1 0 R >>\nstartxref\n$xrefOffset\n%%EOF\n');
  return _PdfFixture(output.takeBytes(), unusedPayload);
}

Future<List<(int, int)>> _comparePage(File file, int number, int count) async {
  final size = await file.length();
  final calls = <(int, int)>[];
  final remote = await RemotePdfReader.renderPage(
    size: size,
    read: (offset, length) async {
      calls.add((offset, length));
      final input = await file.open();
      try {
        await input.setPosition(offset);
        return await input.read(length);
      } finally {
        await input.close();
      }
    },
    sourceName: 'sample.pdf',
    pageNumber: number,
    expectedPageCount: count,
  );
  final local = await RemotePdfReader.renderPage(
    size: size,
    read: (_, _) async => throw StateError('原件应走本地路径'),
    sourceName: 'sample.pdf',
    pageNumber: number,
    expectedPageCount: count,
    localPath: file.path,
  );
  expect(remote, orderedEquals(local));
  final total = calls.fold(0, (sum, call) => sum + call.$2);
  printOnFailure(
    '$count 页，第 $number 页，读取 $total / $size 字节，${calls.length} 次请求',
  );
  if (Platform.environment.containsKey('VENERA_PDF_SAMPLES')) {
    stdout.writeln(
      'PDF $count / $number: $total / $size bytes, ${calls.length} requests',
    );
  }
  expect(total, greaterThan(0));
  expect(total, lessThan(size ~/ 2));
  expect(total, lessThanOrEqualTo(32 * 1024 * 1024));
  var end = 0;
  calls.sort((a, b) => a.$1.compareTo(b.$1));
  for (final (offset, length) in calls) {
    expect(offset, greaterThanOrEqualTo(end), reason: '不应重复请求缓存区间');
    expect(length, inInclusiveRange(1, 2 * 1024 * 1024));
    end = offset + length;
    expect(end, lessThanOrEqualTo(size));
  }
  return calls;
}

// 每页的色块和尺寸均不同，内容流分散在独立窗口，防止只读到字典就返回白页。
Uint8List _pagedFixture({required bool linear, bool fillMiddle = false}) {
  final data = BytesBuilder(copy: false);
  final offsets = List.filled(linear ? 25 : 28, 0);
  void text(String value) => data.add(ascii.encode(value));
  void object(int id, String body) {
    offsets[id] = data.length;
    text('$id 0 obj\n$body\nendobj\n');
  }

  String fixed(int n) => n.toString().padLeft(10, '0');
  String xref() =>
      'xref\n0 ${offsets.length}\n0000000000 65535 f \n'
      '${offsets.skip(1).map((n) => '${fixed(n)} 00000 n \n').join()}'
      'trailer\n<< /Size ${offsets.length} /Root 1 0 R >>\n';
  text('%PDF-1.7\n');
  final header = data.length;
  var firstXref = 0;
  var hint = 0;
  var hintLength = 0;
  String linearization(int size, int end, int table) =>
      '23 0 obj\n<< /Linearized 1 /L ${fixed(size)} /O 3 /E ${fixed(end)} '
      '/N 10 /T ${fixed(table)} /H [${fixed(hint)} ${fixed(hintLength)}] >>\nendobj\n';
  if (linear) {
    offsets[23] = header;
    text(linearization(0, 0, 0));
    firstXref = data.length;
    text(xref());
    text('startxref\n0\n%%EOF\n');
    hint = data.length;
    // 提示表的每页对象数差值位宽为零。首页交叉引用表已列出所有对象，
    // 无 Prev 链，PDFium 无法从提示继续定位非首页，转而要求全文。
    final bits = ByteData(64)
      ..setUint32(0, 2)
      ..setUint32(4, 1024)
      ..setUint32(10, 100);
    object(
      24,
      '<< /Length 64 /S 36 >>\nstream\n${ascii.decode(bits.buffer.asUint8List())}\nendstream',
    );
    hintLength = data.length - hint;
  }
  object(1, '<< /Type /Catalog /Pages 2 0 R >>');
  String kids(int first, int count) =>
      List.generate(count, (i) => '${first + i} 0 R').join(' ');
  if (linear) {
    object(2, '<< /Type /Pages /Kids [${kids(3, 10)}] /Count 10 >>');
  } else {
    object(2, '<< /Type /Pages /Kids [${kids(23, 5)}] /Count 10 >>');
    object(
      23,
      '<< /Type /Pages /Parent 2 0 R /Kids [${kids(3, 6)}] /Count 6 >>',
    );
    for (var i = 24; i <= 27; i++) {
      object(
        i,
        '<< /Type /Pages /Parent 2 0 R /Kids [${i - 15} 0 R] /Count 1 >>',
      );
    }
  }
  for (var i = 0; i < 10; i++) {
    final parent = linear
        ? 2
        : i < 6
        ? 23
        : i + 18;
    object(
      3 + i,
      '<< /Type /Page /Parent $parent 0 R /MediaBox [0 0 ${80 + i} 80] '
      '/Resources << >> /Contents ${13 + i} 0 R >>',
    );
  }
  final gap = Uint8List(384 * 1024)..fillRange(0, 384 * 1024, 32);
  var firstEnd = 0;
  for (var i = 0; i < 10; i++) {
    if (i > 0 && !fillMiddle) data.add(gap);
    var stream = '0.$i 0.4 0.7 rg 0 0 90 80 re f';
    if (fillMiddle && i == 5) {
      // 让第六页的内容流横跨整个中间窗口，两端的字典和 xref 可分别读取。
      const window = 256 * 1024;
      text(' ' * (window - 1024 - data.length));
      stream = stream.padLeft(window + 2048);
    }
    object(
      13 + i,
      '<< /Length ${stream.length} >>\nstream\n$stream\nendstream',
    );
    if (i == 0) firstEnd = data.length;
  }
  data.add(fillMiddle ? Uint8List.sublistView(gap, 0, 8192) : gap);
  final table = data.length;
  text(xref());
  text('startxref\n${linear ? firstXref : table}\n%%EOF\n');
  final bytes = data.takeBytes();
  if (linear) {
    bytes.setAll(
      header,
      ascii.encode(
        linearization(bytes.length, firstEnd, table + 'xref\n0 25\n'.length),
      ),
    );
    bytes.setAll(firstXref, ascii.encode(xref()));
  }
  return bytes;
}
