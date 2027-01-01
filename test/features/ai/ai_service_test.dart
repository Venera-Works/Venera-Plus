import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';

void main() {
  late HttpServer server;
  late AiProfile profile;
  final service = AiService.instance;

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    profile = AiProfile(
      name: '本机',
      address: 'http://127.0.0.1:${server.port}/',
      apiKey: 'private-test-value',
      model: 'comic',
    );
  });
  tearDown(() async => server.close(force: true));

  test('兼容接口处理模型 ID、对话文本和自定义根路径', () async {
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      expect(
        request.headers.value('Authorization'),
        'Bearer private-test-value',
      );
      if (request.method == 'GET') {
        request.response.write(
          '{"data":[{"id":"z"},{"id":"comic"},{"id":"z"},{"other":1}]}',
        );
      } else {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        expect(body['model'], 'comic');
        expect(body['messages'], [
          {'role': 'system', 'content': 'rules'},
          {'role': 'user', 'content': 'titles'},
        ]);
        request.response.write(
          '{"choices":[{"message":{"content":"  ok  "}}]}',
        );
      }
      await request.response.close();
    });
    expect(await service.models(profile, CancelToken()), ['comic', 'z']);
    expect(
      await service.complete(
        profile: profile,
        system: 'rules',
        prompt: 'titles',
      ),
      'ok',
    );
    expect(paths, ['/v1/models', '/v1/chat/completions']);
    expect(
      AiProfile.parseBaseUrl('https://example.org/proxy/v2/').toString(),
      'https://example.org/proxy/v2',
    );
  });

  test('错误正文和鉴权内容不进入提示，更换服务地址不沿用旧密钥', () async {
    server.listen((request) async {
      request.response.statusCode = 403;
      request.response.write('private-test-value, private-comic-name');
      await request.response.close();
    });
    await expectLater(
      service.models(profile, CancelToken()),
      throwsA(
        isA<AiServiceException>().having(
          (e) => e.message,
          'message',
          allOf(contains('403'), isNot(contains('private'))),
        ),
      ),
    );
    final moved = AiProfile(
      previous: profile,
      name: '其他',
      address: 'https://other.example',
      apiKey: null,
      model: 'comic',
    );
    expect(moved.hasKey, isFalse);
  });

  test('拒绝模型端重定向与回显认证头的错误响应', () async {
    var calls = 0;
    server.listen((request) async {
      if (++calls == 1) {
        request.response.statusCode = 302;
        request.response.headers.set('Location', '/unexpected');
      } else {
        request.response.write('Bearer private-test-value');
      }
      await request.response.close();
    });
    for (var i = 1; i <= 2; i++) {
      await expectLater(
        service.models(profile, CancelToken()),
        throwsA(
          isA<AiServiceException>().having(
            (e) => e.message,
            'message',
            isNot(contains('private-test-value')),
          ),
        ),
      );
      expect(calls, i);
    }
  });
}
