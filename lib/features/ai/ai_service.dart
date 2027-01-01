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
    final baseUrl = parseBaseUrl(address);
    final key =
        apiKey?.trim() ??
        (previous != null && previous.baseUrl == baseUrl ? previous._key : '');
    return AiProfile._(
      previous?.id ?? const Uuid().v4(),
      name.trim(),
      baseUrl,
      key,
      model.trim(),
    );
  }

  static Uri parseBaseUrl(String address) {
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
    return uri.replace(path: path.isEmpty ? '/v1' : path);
  }

  void validate({bool requireName = true, bool requireModel = true}) {
    if (requireName && name.isEmpty) {
      throw AiServiceException('Enter a service name.'.tl);
    }
    if (requireModel && model.isEmpty) {
      throw AiServiceException('Enter or select a model.'.tl);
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
    parseBaseUrl(data['baseUrl'] as String),
    data['apiKey'] as String,
    data['model'] as String,
  )..validate();

  Map<String, String> _toJson() => {
    'id': id,
    'name': name,
    'baseUrl': baseUrl.toString(),
    'apiKey': _key,
    'model': model,
  };
}

class AiConfiguration {
  const AiConfiguration(this.profiles, this.activeId);

  final List<AiProfile> profiles;
  final String? activeId;

  AiProfile? get active =>
      profiles.where((profile) => profile.id == activeId).firstOrNull;
}

class AiService {
  AiService._();

  static final instance = AiService._();

  // 与 appdata、漫画源目录和 .venera 的打包清单隔离。
  File get _file => File('${App.dataPath}/ai_services.json');
  Future<void> _writes = Future.value();

  Future<AiConfiguration> _read() async {
    final file = _file;
    try {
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

  Future<AiConfiguration> settings() async {
    await _writes;
    return _read();
  }

  Future<AiProfile?> activeProfile() async => (await settings()).active;

  Future<void> _update(AiConfiguration Function(AiConfiguration) change) {
    final result = _writes.then((_) async {
      final next = change(await _read());
      final file = _file;
      final pending = File('${file.path}.pending');
      try {
        await pending.writeAsString(
          jsonEncode({
            'profiles': next.profiles.map((p) => p._toJson()).toList(),
            'activeId': next.activeId,
          }),
          flush: true,
        );
        await pending.rename(file.path);
      } on FileSystemException {
        try {
          if (await pending.exists()) await pending.delete();
        } on FileSystemException {
          // 清理失败仍向用户报告本次保存失败。
        }
        throw AiServiceException('Could not save local AI settings.'.tl);
      }
    });
    _writes = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> save(AiProfile profile) => _update((settings) {
    profile.validate();
    final profiles = settings.profiles;
    if (profiles.any((p) => p.name == profile.name && p.id != profile.id)) {
      throw AiServiceException('This service name is already in use.'.tl);
    }
    final index = profiles.indexWhere((p) => p.id == profile.id);
    if (index == -1) {
      return AiConfiguration([...profiles, profile], settings.activeId);
    }
    profiles[index] = profile;
    return settings;
  });

  Future<void> delete(String id) => _update(
    (settings) => AiConfiguration(
      settings.profiles.where((p) => p.id != id).toList(),
      settings.activeId == id ? null : settings.activeId,
    ),
  );

  Future<void> select(String? id) => _update(
    (settings) => AiConfiguration(
      settings.profiles,
      settings.profiles.any((p) => p.id == id) ? id : null,
    ),
  );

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
      if (profile.hasKey && text.contains('Bearer ${profile._key}')) {
        throw const FormatException();
      }
      return jsonDecode(text);
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status != null) {
        throw AiServiceException(
          'AI service returned HTTP @status. Check the URL, key and model.'
              .tlParams({'status': status}),
        );
      }
      throw AiServiceException(
        CancelToken.isCancel(error)
            ? 'AI request canceled.'.tl
            : 'Could not reach the AI service. Check the URL and network.'.tl,
      );
    } on FormatException {
      throw AiServiceException(
        'Invalid AI response. Check the service and model.'.tl,
      );
    } finally {
      dio.close(force: true);
    }
  }
}
