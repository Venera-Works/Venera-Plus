import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/foundation/js_engine.dart';
import 'package:venera_plus/foundation/js_websocket.dart';

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:io';

import 'package:venera_plus/foundation/log.dart';

const _ciRequireQuickJs = bool.fromEnvironment('CI_REQUIRE_QUICKJS');

void main() {
  test('QuickJS 数值缓冲与循环对象保持引用释放行为', () {
    final reference = _CountedJsReference();
    final bytes = Uint8List.fromList([0, 1, 2, 3, 254, 255]);
    final view = Uint8List.sublistView(bytes, 1, 5);
    final graph = <Object?>[];
    final child = <String, Object?>{
      'bytes': Uint8List(256 * 1024),
      'view': view,
      'signed': Int32List.fromList([-1, 0, 1]),
      'floats': Float64List.fromList([-1.5, 0, 1.5]),
      'data': ByteData.sublistView(bytes),
      'callback': reference,
      'parent': graph,
    };
    graph.addAll([child, child, reference, graph]);

    JSRef.dupRecursive(graph);
    expect(reference.duplicates, 2);
    JSRef.freeRecursive(graph);
    expect(reference.releases, 2);
    expect(reference.destroyed, 0);
    expect(bytes, [0, 1, 2, 3, 254, 255]);
    expect(view, [1, 2, 3, 254]);
    reference.free();
    expect(reference.destroyed, 1);
  });

  test(
    'QuickJS ArrayBuffer 转移后旧视图失效且新缓冲保留数据',
    () {
      final engine = FlutterQjs();
      addTearDown(engine.close);
      final result = engine.evaluate(r'''
        (() => {
          const buffer = new ArrayBuffer(8);
          const bytes = new Uint8Array(buffer);
          const data = new DataView(buffer);
          bytes.set([1, 2, 3, 4]);
          const moved = buffer.transfer(12);
          const values = new Uint8Array(moved);
          let dataDetached = false;
          try { data.getUint8(0); } catch (error) {
            dataDetached = error instanceof TypeError;
          }
          return {
            oldBufferLength: buffer.byteLength,
            oldViewLength: bytes.length,
            oldViewEmpty: bytes[0] === undefined,
            dataDetached,
            movedLength: moved.byteLength,
            values: Array.from(values)
          };
        })()
      ''');
      expect(result['oldBufferLength'], 0);
      expect(result['oldViewLength'], 0);
      expect(result['oldViewEmpty'], isTrue);
      expect(result['dataDetached'], isTrue);
      expect(result['movedLength'], 12);
      expect(result['values'], [1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0]);
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );

  test(
    'QuickJS Promise 字节子视图与 Map 返回后仍可继续执行并关闭',
    () async {
      final initScript = await File('assets/init.js').readAsBytes();
      JsEngine.cacheJsInit(initScript);
      addTearDown(() => JsEngine().dispose());
      await JsEngine().init();
      final result = await JsEngine().runCode(r'''
        (async () => {
          const values = new Uint8Array([9, 1, 2, 254, 255, 8]);
          const bytes = await Promise.resolve(values.subarray(1, 5));
          return {
            bytes: bytes.buffer.slice(bytes.byteOffset, bytes.byteOffset + bytes.byteLength),
            nested: {length: bytes.length, ok: true}
          };
        })()
      ''');
      expect(result['bytes'], Uint8List.fromList([1, 2, 254, 255]));
      expect(result['nested'], {'length': 4, 'ok': true});
      expect(await JsEngine().runCode('1 + 1'), 2);
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );

  test(
    'QuickJS HtmlNode.toElement 可读取链接，文本和注释节点返回 null',
    () async {
      JsEngine.cacheJsInit(await File('assets/init.js').readAsBytes());
      addTearDown(() => JsEngine().dispose());
      await JsEngine().init();
      final result = await JsEngine().runCode(r'''
        (() => {
          const doc = new HtmlDocument('<p>Text<a href="/book">Book</a><!--note--></p>');
          try {
            const [text, link, comment] = doc.querySelector('p').nodes;
            const element = link.toElement();
            return {
              href: element?.attributes.href,
              label: element?.text,
              textIsNull: text.toElement() === null,
              commentIsNull: comment.toElement() === null
            };
          } finally {
            doc.dispose();
          }
        })()
      ''');
      expect(result['href'], '/book');
      expect(result['label'], 'Book');
      expect(result['textIsNull'], isTrue);
      expect(result['commentIsNull'], isTrue);
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );

  test('read-only source retry recognizes malformed JSON responses', () {
    expect(
      JsEngine.debugIsRetryableReadError(
        Exception('SyntaxError: unexpected token < in JSON'),
      ),
      isTrue,
    );
    expect(
      JsEngine.debugIsRetryableReadError(
        Exception('JSException: Syntax error: unexpected end of input'),
      ),
      isTrue,
    );
  });

  test('read-only source retry recognizes transient network failures', () {
    for (final message in [
      'Connection timed out',
      'Connection reset by peer',
      'Connection terminated during handshake',
      'Response ended prematurely',
      'HTTP/2 stream was reset',
    ]) {
      expect(JsEngine.debugIsRetryableReadError(Exception(message)), isTrue);
    }
  });

  test('read-only source retry ignores unrelated failures', () {
    expect(
      JsEngine.debugIsRetryableReadError(
        Exception('SyntaxError: missing ) after argument list'),
      ),
      isFalse,
    );
    expect(
      JsEngine.debugIsRetryableReadError(Exception('Invalid Status Code: 403')),
      isFalse,
    );
  });
  test('reset waits for the old WebSocket bridge to dispose', () async {
    final disposeStarted = Completer<void>();
    final allowDispose = Completer<void>();
    var created = 0;
    JsEngine.cacheJsInit(Uint8List(0));
    Log.isMuted = true;
    JsEngine.debugCreateWebSocketBridge = () {
      created++;
      return created == 1
          ? _BlockingWebSocketBridge(disposeStarted, allowDispose)
          : JsWebSocketBridge();
    };
    addTearDown(() async {
      if (!allowDispose.isCompleted) allowDispose.complete();
      Log.isMuted = false;
      await JsEngine().dispose();
      JsEngine.debugResetWebSocketBridgeFactory();
    });

    await JsEngine().init();
    final reset = JsEngine.reset();
    await disposeStarted.future;
    expect(created, 1);

    allowDispose.complete();
    await reset;
    expect(created, 2);
  });

  test(
    'QuickJS Network.WebSocket wrapper maps Promise operations',
    () async {
      final initScript = await File('assets/init.js').readAsBytes();
      final calls = <Map<String, dynamic>>[];
      final bridge = _RecordingWebSocketBridge(calls);
      JsEngine.cacheJsInit(initScript);
      JsEngine.debugCreateWebSocketBridge = () => bridge;
      addTearDown(() async {
        await JsEngine().dispose();
        JsEngine.debugResetWebSocketBridgeFactory();
      });

      await JsEngine().init();
      final result = await JsEngine().runCode(r'''
      (async () => {
        const socket = await Network.WebSocket.connect(
          "wss://example.com/socket",
          {"X-Test": "yes"},
          {protocols: ["test"], connectTimeoutMs: 50}
        );
        await socket.send(new Uint8Array([1, 2, 3]));
        const message = await socket.receive();
        const beforeClose = socket.closed;
        await socket.close();
        await socket.close();
        return {
          id: socket.id,
          protocol: socket.protocol,
          message,
          beforeClose,
          afterClose: socket.closed
        };
      })()
    ''');

      expect(result['id'], 7);
      expect(result['protocol'], 'test');
      expect(result['message'], {'type': 'message', 'data': 'hello'});
      expect(result['beforeClose'], isFalse);
      expect(result['afterClose'], isTrue);
      expect(calls.map((call) => call['function']), [
        'connect',
        'send',
        'receive',
        'close',
      ]);
      expect(calls[1]['data'], isA<Uint8List>());
      expect(calls[1]['data'], Uint8List.fromList([1, 2, 3]));
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );

  group('JsEngine gzip _convert', () {
    test('normal gzip roundtrip preserves bytes and returns Uint8List', () {
      final original = Uint8List.fromList([1, 2, 3, 4, 5, 255, 0, 128]);
      final encoded = JsEngine.debugConvert({
        'type': 'gzip',
        'value': original,
        'isEncode': true,
      });
      expect(encoded, isA<Uint8List>());
      expect((encoded as Uint8List).length, greaterThan(0));

      final decoded = JsEngine.debugConvert({
        'type': 'gzip',
        'value': encoded,
        'isEncode': false,
      });
      expect(decoded, isA<Uint8List>());
      expect(decoded, equals(original));
    });

    test('compatible with generic List<int> and List input', () {
      final listInt = <int>[10, 20, 30, 40];
      final encoded = JsEngine.debugConvert({
        'type': 'gzip',
        'value': listInt,
        'isEncode': true,
      });
      expect(encoded, isA<Uint8List>());

      final genericList = <dynamic>[...encoded as Uint8List];
      final decoded = JsEngine.debugConvert({
        'type': 'gzip',
        'value': genericList,
        'isEncode': false,
      });
      expect(decoded, isA<Uint8List>());
      expect(decoded, equals(Uint8List.fromList(listInt)));
    });

    test('Unicode text utf8 bytes roundtrip via gzip', () {
      const text = '你好，世界！🚀 Gzip 编解码测试 12345 \u0000 \u{1F600}';
      final utf8Bytes = Uint8List.fromList(utf8.encode(text));
      final compressed =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': utf8Bytes,
                'isEncode': true,
              })
              as Uint8List;
      final decompressed =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': compressed,
                'isEncode': false,
              })
              as Uint8List;
      expect(utf8.decode(decompressed), equals(text));
    });

    test('empty buffer gzip roundtrip', () {
      final empty = Uint8List(0);
      final encoded =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': empty,
                'isEncode': true,
              })
              as Uint8List;
      expect(encoded.length, greaterThan(0));

      final decoded =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': encoded,
                'isEncode': false,
              })
              as Uint8List;
      expect(decoded.length, equals(0));
    });

    test(
      'decoding empty or non-gzip or corrupted input returns null without crash',
      () {
        Log.isMuted = true;
        addTearDown(() => Log.isMuted = false);

        expect(
          JsEngine.debugConvert({
            'type': 'gzip',
            'value': Uint8List.fromList([1, 2, 3, 4, 5]),
            'isEncode': false,
          }),
          isNull,
        );

        final validGzip = Uint8List.fromList(
          gzip.encode(List<int>.generate(128, (index) => index)),
        );
        validGzip[validGzip.length - 1] ^= 0xff;
        final truncated = validGzip;
        expect(
          JsEngine.debugConvert({
            'type': 'gzip',
            'value': truncated,
            'isEncode': false,
          }),
          isNull,
        );
      },
    );

    test('large payload roundtrip', () {
      final largeBytes = Uint8List.fromList(
        List.generate(100000, (i) => i % 256),
      );
      final encoded =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': largeBytes,
                'isEncode': true,
              })
              as Uint8List;
      final decoded =
          JsEngine.debugConvert({
                'type': 'gzip',
                'value': encoded,
                'isEncode': false,
              })
              as Uint8List;
      expect(decoded, equals(largeBytes));
    });

    test('invalid input value type returns null', () {
      Log.isMuted = true;
      addTearDown(() => Log.isMuted = false);

      expect(
        JsEngine.debugConvert({
          'type': 'gzip',
          'value': 'not a byte buffer',
          'isEncode': true,
        }),
        isNull,
      );
      expect(
        JsEngine.debugConvert({
          'type': 'gzip',
          'value': null,
          'isEncode': true,
        }),
        isNull,
      );
    });
  });

  test(
    'QuickJS Convert.encodeGzip and Convert.decodeGzip normal, Unicode, empty, corrupt, large payload and error handling',
    () async {
      final initScript = await File('assets/init.js').readAsBytes();
      JsEngine.cacheJsInit(initScript);
      addTearDown(() async {
        await JsEngine().dispose();
      });

      await JsEngine().init();

      final result = await JsEngine().runCode(r'''
      (() => {
        // 1. Normal roundtrip
        const rawStr = "Hello Gzip World!";
        const utf8Buf = Convert.encodeUtf8(rawStr);
        const gzipped = Convert.encodeGzip(utf8Buf);
        const unzipped = Convert.decodeGzip(gzipped);
        const restored = Convert.decodeUtf8(unzipped);

        // 2. Byte array roundtrip
        const sampleBytes = new Uint8Array([10, 20, 30, 40, 50, 255, 0, 128]);
        const sampleGzip = Convert.encodeGzip(sampleBytes.buffer);
        const sampleRestored = new Uint8Array(Convert.decodeGzip(sampleGzip));
        let sampleMatch = sampleBytes.length === sampleRestored.length;
        for (let i = 0; i < sampleBytes.length; i++) {
          if (sampleBytes[i] !== sampleRestored[i]) {
            sampleMatch = false;
            break;
          }
        }

        // 3. Unicode roundtrip
        const unicodeStr = "你好，世界！🚀 QuickJS Gzip 测试 漢字 12345 \u0000 \u{1F600}";
        // QuickJS string interop is NUL-terminated; test gzip using raw bytes.
        const [prefix, suffix] = unicodeStr.split("\u0000").map(
          part => new Uint8Array(Convert.encodeUtf8(part))
        );
        const unicodeUtf8 = new Uint8Array(prefix.length + 1 + suffix.length);
        unicodeUtf8.set(prefix);
        unicodeUtf8.set(suffix, prefix.length + 1);
        const unicodeGzip = Convert.encodeGzip(unicodeUtf8.buffer);
        const unicodeRestored = Convert.decodeGzip(unicodeGzip);

        // 4. Empty buffer roundtrip and empty decode error
        const emptyBuf = new ArrayBuffer(0);
        const emptyGzip = Convert.encodeGzip(emptyBuf);
        const emptyUnzipped = Convert.decodeGzip(emptyGzip);
        let emptyDecodeThrew = false;
        try {
          Convert.decodeGzip(new ArrayBuffer(0));
        } catch (e) {
          emptyDecodeThrew = true;
        }

        // 5. Non-gzip / corrupted input throws
        let nonGzipThrew = false;
        try {
          Convert.decodeGzip(new Uint8Array([1, 2, 3, 4, 5]).buffer);
        } catch (e) {
          nonGzipThrew = true;
        }

        let corruptedThrew = false;
        try {
          const valid = Convert.encodeGzip(Convert.encodeUtf8("some long text for testing"));
          const corrupted = new Uint8Array(valid.slice(0));
          corrupted[corrupted.length - 8] ^= 0xff; // Corrupt the gzip CRC32.
          Convert.decodeGzip(corrupted.buffer);
        } catch (e) {
          corruptedThrew = true;
        }

        // 6. Large payload
        const largeStr = "ABCDEF1234567890".repeat(5000);
        const largeUtf8 = Convert.encodeUtf8(largeStr);
        const largeGzip = Convert.encodeGzip(largeUtf8);
        const largeUnzipped = Convert.decodeGzip(largeGzip);
        const largeRestored = Convert.decodeUtf8(largeUnzipped);

        // 7. Bridge exception / invalid input error throwing
        let bridgeEncodeNullThrew = false;
        try {
          Convert.encodeGzip(null);
        } catch (e) {
          bridgeEncodeNullThrew = true;
        }

        let bridgeDecodeNullThrew = false;
        try {
          Convert.decodeGzip(null);
        } catch (e) {
          bridgeDecodeNullThrew = true;
        }

        return {
          restored,
          sampleMatch,
          unicodeRestored,
          emptyGzipLen: emptyGzip.byteLength,
          emptyUnzippedLen: emptyUnzipped.byteLength,
          emptyDecodeThrew,
          nonGzipThrew,
          corruptedThrew,
          largeMatch: largeRestored === largeStr,
          largeCompressedSmaller: largeGzip.byteLength < largeUtf8.byteLength,
          bridgeEncodeNullThrew,
          bridgeDecodeNullThrew
        };
      })()
    ''');

      expect(result['restored'], equals('Hello Gzip World!'));
      expect(result['sampleMatch'], isTrue);
      expect(
        utf8.decode(result['unicodeRestored'] as Uint8List),
        equals('你好，世界！🚀 QuickJS Gzip 测试 漢字 12345 \u0000 \u{1F600}'),
      );
      expect(result['emptyGzipLen'], greaterThan(0));
      expect(result['emptyUnzippedLen'], equals(0));
      expect(result['emptyDecodeThrew'], isTrue);
      expect(result['nonGzipThrew'], isTrue);
      expect(result['corruptedThrew'], isTrue);
      expect(result['largeMatch'], isTrue);
      expect(result['largeCompressedSmaller'], isTrue);
      expect(result['bridgeEncodeNullThrew'], isTrue);
      expect(result['bridgeDecodeNullThrew'], isTrue);
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );

  test(
    'QuickJS Comment constructor supports userId, replyToId, replyToUserName with backward compatibility',
    () async {
      final initScript = await File('assets/init.js').readAsBytes();
      JsEngine.cacheJsInit(initScript);
      addTearDown(() async {
        await JsEngine().dispose();
      });

      await JsEngine().init();

      final result = await JsEngine().runCode(r'''
      (() => {
        const fullComment = new Comment({
          userName: "alice",
          avatar: "https://example.com/avatar.png",
          content: "great comic",
          time: "2026-09-05 12:00:00",
          replyCount: 5,
          id: "1001",
          isLiked: true,
          score: 42,
          voteStatus: 1,
          userId: "user_001",
          replyToId: "999",
          replyToUserName: "bob"
        });

        const legacyComment = new Comment({
          userName: "charlie",
          content: "legacy comment without reply fields"
        });

        return {
          full: {
            userName: fullComment.userName,
            avatar: fullComment.avatar,
            content: fullComment.content,
            time: fullComment.time,
            replyCount: fullComment.replyCount,
            id: fullComment.id,
            isLiked: fullComment.isLiked,
            score: fullComment.score,
            voteStatus: fullComment.voteStatus,
            userId: fullComment.userId,
            replyToId: fullComment.replyToId,
            replyToUserName: fullComment.replyToUserName
          },
          legacy: {
            userName: legacyComment.userName,
            content: legacyComment.content,
            userId: legacyComment.userId,
            replyToId: legacyComment.replyToId,
            replyToUserName: legacyComment.replyToUserName
          }
        };
      })()
    ''');

      expect(
        result['full'],
        equals({
          'userName': 'alice',
          'avatar': 'https://example.com/avatar.png',
          'content': 'great comic',
          'time': '2026-09-05 12:00:00',
          'replyCount': 5,
          'id': '1001',
          'isLiked': true,
          'score': 42,
          'voteStatus': 1,
          'userId': 'user_001',
          'replyToId': '999',
          'replyToUserName': 'bob',
        }),
      );

      expect(result['legacy']['userName'], equals('charlie'));
      expect(
        result['legacy']['content'],
        equals('legacy comment without reply fields'),
      );
      expect(result['legacy']['userId'], isNull);
      expect(result['legacy']['replyToId'], isNull);
      expect(result['legacy']['replyToUserName'], isNull);
    },
    skip: _qjsAvailable() ? false : 'flutter_qjs native library is unavailable',
  );
}

class _CountedJsReference extends JSRef {
  int duplicates = 0;
  int releases = 0;
  int destroyed = 0;

  @override
  void dup() {
    duplicates++;
    super.dup();
  }

  @override
  void free() {
    releases++;
    super.free();
  }

  @override
  void destroy() => destroyed++;
}

class _BlockingWebSocketBridge extends JsWebSocketBridge {
  _BlockingWebSocketBridge(this.started, this.release);

  final Completer<void> started;
  final Completer<void> release;

  @override
  Future<void> dispose() async {
    started.complete();
    await release.future;
    await super.dispose();
  }
}

class _RecordingWebSocketBridge extends JsWebSocketBridge {
  _RecordingWebSocketBridge(this.calls);

  final List<Map<String, dynamic>> calls;

  @override
  Future<Object?> handle(Map<String, dynamic> message) async {
    calls.add(Map<String, dynamic>.from(message));
    return switch (message['function']) {
      'connect' => {'id': 7, 'protocol': 'test'},
      'receive' => {'type': 'message', 'data': 'hello'},
      'send' || 'close' => null,
      _ => throw StateError('unexpected operation'),
    };
  }
}

bool _qjsAvailable() {
  try {
    final engine = FlutterQjs();
    engine.evaluate('1 + 1');
    engine.close();
    return true;
  } catch (error) {
    if (_ciRequireQuickJs) {
      fail(
        'CI_REQUIRE_QUICKJS=true requires a compatible QuickJS native '
        'library, but it failed to load: $error',
      );
    }
    return false;
  }
}
