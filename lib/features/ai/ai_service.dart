import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/translations.dart';

class AiServiceException implements Exception {
  const AiServiceException(this.message);

  final String message;

  @override
  String toString() => message;
}

class AiProfile {
  AiProfile._(this.id, this.name, this.baseUrl, this._key, this.model);

  final String id;
  final String name;
  final Uri baseUrl;
  final String _key;
  final String model;

  bool get hasKey => _key.isNotEmpty;

  /// 只有原来的地址可以继续使用原密钥，空字符串表示显式清除。
  factory AiProfile({
    AiProfile? previous,
    required String name,
    required String address,
    required String? apiKey,
    required String model,
  }) {
    final baseUrl = parseBaseUrl(address, previous: previous);
    final key =
        apiKey ??
        (previous != null && previous.baseUrl == baseUrl ? previous._key : '');
    return AiProfile._(
      previous?.id ?? const Uuid().v4(),
      name.trim(),
      baseUrl,
      key,
      model.trim(),
    );
  }

  // 显式填写根路径的对话接口时，保留完整地址，避免下次编辑时套用 /v1。
  String get address =>
      baseUrl.path.isEmpty ? '$baseUrl/chat/completions' : baseUrl.toString();

  static Uri parseBaseUrl(String address, {AiProfile? previous}) {
    // 旧版允许基础路径恰好以 /models 或 /chat/completions 结尾。
    // 编辑器原样回填时沿用原路径，只有更改地址才按新输入解析。
    if (previous != null && address.trim() == previous.address) {
      return previous.baseUrl;
    }
    return _parseUrl(address, saved: false);
  }

  static Uri _parseUrl(String address, {required bool saved}) {
    final text = address.trim();
    final uri = Uri.tryParse(text);
    if (uri == null ||
        !const {'https', 'http'}.contains(uri.scheme) ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.port <= 0 ||
        uri.port > 65535 ||
        RegExp(r'[\s\\]').hasMatch(text)) {
      throw AiServiceException(
        'Enter a valid HTTP(S) base URL without credentials, query or fragment.'
            .tl,
      );
    }
    final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    // 旧配置按原路径读取，避免自动将已保存密钥转给另一个接口。
    if (saved) return uri.replace(path: path);
    if (path.isEmpty) return uri.replace(path: '/v1');
    final endpoint = RegExp(r'/+(?:chat/completions|models)$');
    return uri.replace(path: path.replaceFirst(endpoint, ''));
  }

  void validate({
    bool requireName = true,
    bool requireModel = true,
    bool fromStorage = false,
  }) {
    if (requireName && name.isEmpty) {
      throw AiServiceException('Enter a service name.'.tl);
    }
    if (requireModel && model.isEmpty) {
      throw AiServiceException('Enter or select a model.'.tl);
    }
    // 旧配置中的误填密钥仍可编辑、清除，保存和发起请求时严格检查。
    if (!fromStorage && RegExp(r'[^\x21-\x7e]').hasMatch(_key)) {
      throw AiServiceException(
        'Check the API key for spaces or invalid characters.'.tl,
      );
    }
    if (hasKey &&
        baseUrl.scheme != 'https' &&
        baseUrl.host != 'localhost' &&
        InternetAddress.tryParse(baseUrl.host)?.isLoopback != true) {
      throw AiServiceException(
        'Use HTTPS for an API key outside this device.'.tl,
      );
    }
  }

  factory AiProfile._fromJson(Map<String, dynamic> data) => AiProfile._(
    data['id'] as String,
    data['name'] as String,
    _parseUrl(data['baseUrl'] as String, saved: true),
    data['apiKey'] as String,
    data['model'] as String,
  )..validate(fromStorage: true);

  Map<String, String> _toJson() => {
    'id': id,
    'name': name,
    'baseUrl': baseUrl.toString(),
    'apiKey': _key,
    'model': model,
  };
}

class AiUsage {
  const AiUsage({
    this.organizationRequests = 0,
    this.testRequests = 0,
    this.totalTokens = 0,
    this.unreportedRequests = 0,
  });

  final int organizationRequests;
  final int testRequests;
  final int totalTokens;
  final int unreportedRequests;

  int get requests => organizationRequests + testRequests;

  factory AiUsage._fromJson(Map data) => AiUsage(
    organizationRequests: _count(data['organizationRequests']) ?? 0,
    testRequests: _count(data['testRequests']) ?? 0,
    totalTokens: _count(data['totalTokens']) ?? 0,
    unreportedRequests: _count(data['unreportedRequests']) ?? 0,
  );

  Map<String, int> _toJson() => {
    'organizationRequests': organizationRequests,
    'testRequests': testRequests,
    'totalTokens': totalTokens,
    'unreportedRequests': unreportedRequests,
  };

  static int? _count(Object? value) =>
      value is int && value >= 0 ? value : null;

  AiUsage _add(Object? usage, bool isTest) {
    int? tokens;
    if (usage is Map) {
      tokens = _count(usage['total_tokens']);
      final input = _count(usage['prompt_tokens']);
      final output = _count(usage['completion_tokens']);
      if (input != null && output != null) tokens ??= input + output;
    }
    return AiUsage(
      organizationRequests: organizationRequests + (isTest ? 0 : 1),
      testRequests: testRequests + (isTest ? 1 : 0),
      totalTokens: totalTokens + (tokens ?? 0),
      unreportedRequests: unreportedRequests + (tokens == null ? 1 : 0),
    );
  }
}

class AiConfiguration {
  const AiConfiguration(this.profiles, this.activeId, [this._usage = const {}]);

  final List<AiProfile> profiles;
  final String? activeId;
  final Map<String, AiUsage> _usage;

  AiUsage usageFor(String profileId) => _usage[profileId] ?? const AiUsage();

  AiProfile? get active =>
      profiles.where((profile) => profile.id == activeId).firstOrNull;
}

class AiService {
  AiService._();

  static final instance = AiService._();

  // 与 appdata、漫画源目录和 .venera 的打包清单隔离。
  File get _file => File('${App.dataPath}/ai_services.json');
  File get _usageFile => File('${App.dataPath}/ai_usage.json');
  Future<void>? _writes;

  Future<AiConfiguration> _read() async {
    try {
      final file = _file;
      if (!await file.exists()) return const AiConfiguration([], null);
      final data =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      final profiles = (data['profiles'] as List)
          .cast<Map<String, dynamic>>()
          .map(AiProfile._fromJson)
          .toList();
      return AiConfiguration(profiles, data['activeId'] as String?);
    } catch (_) {
      // 解码异常可能包含文件正文，不能将原始异常展示或写入日志。
      throw AiServiceException('Could not read local AI settings.'.tl);
    }
  }

  Future<Map<String, AiUsage>> _readUsage() async {
    final file = _usageFile;
    try {
      if (!await file.exists()) return {};
      final data = jsonDecode(await file.readAsString());
      if (data is Map<String, dynamic>) {
        return {
          for (final entry in data.entries)
            if (entry.value is Map)
              entry.key: AiUsage._fromJson(entry.value as Map),
        };
      }
    } on FormatException {
      // 损坏的统计文件不影响服务配置。
    } on FileSystemException {
      throw AiServiceException('Could not read local AI usage.'.tl);
    }
    return {};
  }

  Future<AiConfiguration> settings() async {
    await _writes;
    final config = await _read();
    try {
      return AiConfiguration(
        config.profiles,
        config.activeId,
        await _readUsage(),
      );
    } on AiServiceException {
      return config;
    }
  }

  Future<AiProfile?> activeProfile() async {
    await _writes;
    return (await _read()).active;
  }

  Future<void> _enqueue(Future<void> Function() write) {
    final result = _writes?.then((_) => write()) ?? write();
    // 只保留尚未结束的队列。失败传给原调用者，不影响后续读写。
    late final Future<void> tail;
    tail = result
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (identical(_writes, tail)) _writes = null;
        });
    _writes = tail;
    return result;
  }

  Future<void> _write(File file, Map<String, Object?> data) async {
    final pending = File('${file.path}.pending');
    try {
      await pending.writeAsString(jsonEncode(data), flush: true);
      await pending.rename(file.path);
    } on FileSystemException {
      try {
        if (await pending.exists()) await pending.delete();
      } on FileSystemException {
        // 清理失败仍向用户报告本次保存失败。
      }
      throw AiServiceException('Could not save local AI settings.'.tl);
    }
  }

  Future<void> _update(AiConfiguration Function(AiConfiguration) change) =>
      _enqueue(() async {
        final next = change(await _read());
        await _write(_file, {
          'profiles': next.profiles.map((p) => p._toJson()).toList(),
          'activeId': next.activeId,
        });
      });

  Future<void> save(AiProfile profile, {bool? selectForOrganization}) =>
      _update((settings) {
        profile.validate();
        final profiles = settings.profiles;
        if (profiles.any((p) => p.name == profile.name && p.id != profile.id)) {
          throw AiServiceException('This service name is already in use.'.tl);
        }
        final index = profiles.indexWhere((p) => p.id == profile.id);
        final active = switch (selectForOrganization) {
          true => profile.id,
          false when settings.activeId == profile.id => null,
          _ => settings.activeId,
        };
        if (index == -1) {
          return AiConfiguration([...profiles, profile], active);
        }
        profiles[index] = profile;
        return AiConfiguration(profiles, active);
      });

  Future<void> delete(String id) async {
    await _update(
      (settings) => AiConfiguration(
        settings.profiles.where((p) => p.id != id).toList(),
        settings.activeId == id ? null : settings.activeId,
      ),
    );
    try {
      await clearUsage(id);
    } on AiServiceException {
      // 已删除服务和密钥，统计清理失败不撤销删除。
    }
  }

  Future<void> select(String? id) => _update(
    (settings) => AiConfiguration(
      settings.profiles,
      settings.profiles.any((p) => p.id == id) ? id : null,
    ),
  );

  Future<void> _writeUsage(Map<String, AiUsage> usage) => _write(_usageFile, {
    for (final entry in usage.entries) entry.key: entry.value._toJson(),
  });

  Future<void> clearUsage([String? profileId]) => _enqueue(() async {
    if (profileId == null) {
      await _writeUsage({});
    } else {
      final usage = await _readUsage();
      if (usage.remove(profileId) != null) await _writeUsage(usage);
    }
  });

  Future<void> _record(AiProfile profile, Object? usage, bool isTest) async {
    try {
      await _enqueue(() async {
        final settings = await _read();
        // 草稿、已删除服务和请求期间被修改的服务均不计入当前配置。
        if (!settings.profiles.any(
          (p) =>
              p.id == profile.id &&
              p.name == profile.name &&
              p.model == profile.model &&
              p.baseUrl == profile.baseUrl &&
              p._key == profile._key,
        )) {
          return;
        }
        final counts = await _readUsage();
        final previous = counts[profile.id] ?? const AiUsage();
        counts[profile.id] = previous._add(usage, isTest);
        await _writeUsage(counts);
      });
    } on AiServiceException {
      // 本机读写失败不影响已成功的对话。
    }
  }

  Future<List<String>> models(AiProfile profile, CancelToken token) async {
    final result = await _request(profile, 'models', cancelToken: token);
    if (result case {'data': List entries}) {
      final ids = <String>{
        for (final entry in entries)
          if (entry case {'id': String id} when id.trim().isNotEmpty) id.trim(),
      };
      if (ids.isNotEmpty) return ids.toList()..sort();
    }
    throw AiServiceException(
      'No models found. Enter the model name manually.'.tl,
    );
  }

  Future<String> complete({
    required AiProfile profile,
    required String system,
    required String prompt,
    CancelToken? cancelToken,
    bool isTest = false,
  }) async {
    final result = await _request(
      profile,
      'chat/completions',
      cancelToken: cancelToken,
      body: {
        'model': profile.model,
        'messages': [
          {'role': 'system', 'content': system},
          {'role': 'user', 'content': prompt},
        ],
        'stream': false,
      },
    );
    if (result case {
      'choices': [{'message': {'content': String content}}, ...],
    } when content.trim().isNotEmpty) {
      final usage = switch (result) {
        {'usage': final value} => value,
        _ => null,
      };
      await _record(profile, usage, isTest);
      return content.trim();
    }
    throw AiServiceException(
      'Invalid AI response. Check the service and model.'.tl,
    );
  }

  Future<Object?> _request(
    AiProfile profile,
    String endpoint, {
    Map<String, Object>? body,
    CancelToken? cancelToken,
  }) async {
    profile.validate(requireName: false, requireModel: body != null);
    // 独立连接，不接入 AppDio 的日志、缓存、Cookie 或证书例外。
    final dio = Dio(
      BaseOptions(
        followRedirects: false,
        receiveDataWhenStatusError: false,
        responseType: ResponseType.plain,
        connectTimeout: const Duration(seconds: 15),
        sendTimeout: const Duration(seconds: 30),
        receiveTimeout: const Duration(seconds: 90),
        headers: {
          if (profile.hasKey)
            HttpHeaders.authorizationHeader: 'Bearer ${profile._key}',
        },
      ),
    );
    try {
      final response = await dio.request<String>(
        '${profile.baseUrl}/$endpoint',
        data: body,
        options: Options(method: body == null ? 'GET' : 'POST'),
        cancelToken: cancelToken,
      );
      final text = response.data ?? '';
      return jsonDecode(
        text,
        reviver: profile.hasKey
            ? (_, value) {
                if (value is String &&
                    (value.contains('Bearer ${profile._key}') ||
                        value == profile._key ||
                        profile._key.length >= 8 &&
                            value.contains(profile._key))) {
                  throw const FormatException();
                }
                return value;
              }
            : null,
      );
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status != null) {
        final message = switch (status) {
          >= 300 && < 400 =>
            'HTTP @status. Redirect blocked. Enter the final API URL.',
          401 ||
          403 => 'HTTP @status. Check the API key and access permissions.',
          404 when body == null =>
            'HTTP @status. Check the models URL or enter a model manually.',
          404 => 'HTTP @status. Check the base URL and model name.',
          429 => 'HTTP @status. Check the quota or try again later.',
          >= 500 =>
            'HTTP @status. The AI service is unavailable. Try again later.',
          _ =>
            'AI service returned HTTP @status. Check the URL, key and model.',
        };
        throw AiServiceException(message.tlParams({'status': status}));
      }
      throw AiServiceException(switch (error.type) {
        DioExceptionType.cancel => 'AI request canceled.'.tl,
        DioExceptionType.connectionTimeout ||
        DioExceptionType.receiveTimeout ||
        DioExceptionType.sendTimeout =>
          'AI request timed out. Check the network or try again later.'.tl,
        DioExceptionType.badCertificate =>
          'Could not verify the AI service certificate.'.tl,
        _ when error.error is HandshakeException =>
          'Could not verify the AI service certificate.'.tl,
        _ => 'Could not reach the AI service. Check the URL and network.'.tl,
      });
    } on FormatException {
      throw AiServiceException(
        'Invalid AI response. Check the service and model.'.tl,
      );
    } finally {
      dio.close(force: true);
    }
  }
}
