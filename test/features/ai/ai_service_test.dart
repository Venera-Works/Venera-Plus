import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_test/flutter_test.dart';
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/foundation/app.dart';

void main() {
  late HttpServer server;
  late AiProfile profile;
  late Directory root;
  final service = AiService.instance;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('venera-ai-');
    App.dataPath = root.path;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    profile = AiProfile(
      name: '本机',
      address: 'http://127.0.0.1:${server.port}/',
      apiKey: 'private-test-value',
      model: 'comic',
    );
  });
  tearDown(() async {
    await server.close(force: true);
    await root.delete(recursive: true);
  });

  test('旧配置可继续编辑，原地址保留密钥，误填密钥只阻止对应服务的请求', () async {
    final file = File('${root.path}/ai_services.json');
    final address = 'http://127.0.0.1:${server.port}/gateway/models';
    await file.writeAsString(
      jsonEncode({
        'profiles': [
          for (final id in ['old', 'mistake'])
            {
              'id': id,
              'name': id,
              'baseUrl': address,
              'model': 'comic',
              'apiKey': id == 'old' ? 'saved-value' : 'bad input',
            },
        ],
        'activeId': 'old',
      }),
    );
    final settings = await service.settings();
    expect(settings.profiles, hasLength(2));
    final original = settings.active!;
    final updated = AiProfile(
      previous: original,
      name: '重命名',
      address: original.address,
      apiKey: null,
      model: original.model,
    );
    await service.save(updated);
    final saved = (await service.activeProfile())!;
    expect(saved.name, '重命名');
    expect(saved.baseUrl.toString(), address);
    expect(saved.hasKey, isTrue);
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      expect(request.headers.value('Authorization'), 'Bearer saved-value');
      request.response.write('{"data":[{"id":"comic"}]}');
      await request.response.close();
    });
    expect(await service.models(saved, CancelToken()), ['comic']);
    await expectLater(
      service.models(settings.profiles.last, CancelToken()),
      throwsA(isA<AiServiceException>()),
    );
    expect(paths, ['/gateway/models/models']);
    await service.delete('mistake');
    expect((await service.settings()).profiles.single.id, 'old');
    final moved = AiProfile(
      previous: saved,
      name: saved.name,
      address: '$address/other/chat/completions',
      apiKey: null,
      model: saved.model,
    );
    expect(moved.hasKey, isFalse);
    expect(moved.baseUrl.toString(), '$address/other');
  });

  test('粘贴完整接口不会重复追加路径，根路径保存后仍可使用', () async {
    final host = 'http://127.0.0.1:${server.port}';
    for (final endpoint in ['models', 'chat/completions']) {
      expect(
        AiProfile.parseBaseUrl('$host/custom/v2/$endpoint/').path,
        '/custom/v2',
      );
    }
    final direct = AiProfile(
      name: '根路径',
      address: '$host/chat/completions',
      apiKey: null,
      model: 'model',
    );
    await service.save(direct, selectForOrganization: true);
    final loaded = (await service.activeProfile())!;
    expect(loaded.address, '$host/chat/completions');
    final paths = <String>[];
    server.listen((request) async {
      paths.add(request.uri.path);
      request.response.write('{"data":[{"id":"local"}]}');
      await request.response.close();
    });
    expect(await service.models(loaded, CancelToken()), ['local']);
    expect(paths, ['/models']);
    expect(
      () => AiProfile.parseBaseUrl('$host/v1?key=value'),
      throwsA(isA<AiServiceException>()),
    );
  });

  test('默认服务显式选择，更新其它配置和失败的保存不改变当前选择', () async {
    await service.save(profile);
    expect(await service.activeProfile(), isNull);
    final other = AiProfile(
      name: '二号',
      address: 'https://example.org',
      apiKey: null,
      model: 'second',
    );
    await service.save(other, selectForOrganization: true);
    await service.save(profile, selectForOrganization: false);
    expect((await service.activeProfile())?.id, other.id);
    final conflicting = AiProfile(
      name: profile.name,
      address: 'https://example.org',
      apiKey: null,
      model: 'new',
    );
    await expectLater(
      service.save(conflicting, selectForOrganization: true),
      throwsA(isA<AiServiceException>()),
    );
    expect((await service.activeProfile())?.id, other.id);
    await service.save(other, selectForOrganization: false);
    expect(await service.activeProfile(), isNull);
    await service.select(profile.id);
    await service.delete(profile.id);
    expect((await service.settings()).activeId, isNull);
  });

  test('只统计已保存的成功对话，缺失用量不估算，重置不影响配置', () async {
    var requests = 0;
    server.listen((request) async {
      await request.drain<void>();
      final usage = switch (++requests) {
        1 => {
          'total_tokens': 25,
          'prompt_tokens': 100,
          'completion_tokens': 20,
        },
        2 => {'prompt_tokens': 7, 'completion_tokens': 3},
        _ => {'total_tokens': -1},
      };
      request.response.write(
        jsonEncode({
          'usage': usage,
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
        }),
      );
      await request.response.close();
    });
    await service.save(profile, selectForOrganization: true);
    Future<String> complete(AiProfile value, {bool test = false}) =>
        service.complete(
          profile: value,
          system: 'catalog',
          prompt: 'private-title',
          isTest: test,
        );
    await complete(profile);
    await complete(profile, test: true);
    await complete(profile);
    await complete(
      AiProfile(
        previous: profile,
        name: profile.name,
        address: profile.address,
        apiKey: null,
        model: 'draft model',
      ),
      test: true,
    );
    final stats = (await service.settings()).usageFor(profile.id);
    expect(stats.requests, 3);
    expect(stats.organizationRequests, 2);
    expect(stats.testRequests, 1);
    expect(stats.totalTokens, 35);
    expect(stats.unreportedRequests, 1);
    final file = File('${root.path}/ai_usage.json');
    final serialized = await file.readAsString();
    expect(serialized, isNot(contains('private')));
    expect(serialized, isNot(contains(profile.address)));
    await service.clearUsage();
    expect((await service.settings()).usageFor(profile.id).requests, 0);
    expect((await service.activeProfile())?.hasKey, isTrue);
    await file.writeAsString('{"truncated"');
    expect(await complete(profile), 'ok');
    expect((await service.settings()).usageFor(profile.id).requests, 1);
    await service.delete(profile.id);
    expect((await service.settings()).usageFor(profile.id).requests, 0);
  });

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
