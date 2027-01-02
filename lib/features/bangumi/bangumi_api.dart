import 'dart:async';

import 'package:venera_plus/features/bangumi/bangumi_models.dart';
import 'package:venera_plus/features/bangumi/bangumi_server.dart';
import 'package:venera_plus/network/app_dio.dart';
import 'package:venera_plus/network/request_scope.dart';

abstract interface class BangumiGateway {
  Future<BangumiUser> currentUser();
  Future<List<BangumiSubject>> searchSubjects(
    String keyword, {
    bool includeMagazines = false,
  });
  Future<BangumiSubject> getSubject(int subjectId);
  Future<List<BangumiSubjectPerson>> getSubjectPersons(int subjectId);
  Future<BangumiCollection?> getCollection(String username, int subjectId);
  Future<void> createCollection(int subjectId, Map<String, dynamic> fields);
  Future<void> patchCollection(int subjectId, Map<String, dynamic> fields);
}

class BangumiApiException implements Exception {
  const BangumiApiException(this.statusCode, this.message);

  static const timeout = BangumiApiException(
    null,
    'Bangumi request timed out. Retry or switch servers in Settings → Bangumi → Website list.',
  );

  final int? statusCode;
  final String message;

  bool get isRetryable =>
      statusCode == null ||
      statusCode == 408 ||
      statusCode == 429 ||
      (statusCode != null && statusCode! >= 500);

  @override
  String toString() => message;
}

class BangumiApi implements BangumiGateway {
  BangumiApi({
    required String token,
    BangumiServer server = bangumiOfficialServer,
    Dio? dio,
  }) : _dio = dio ?? AppDio(),
       _token = token {
    _dio.options.baseUrl = server.apiUrl;
  }

  final Dio _dio;
  final String _token;

  static const _magazinePlatforms = {'杂志', '雜誌', '雑誌'};

  @override
  Future<BangumiUser> currentUser() async {
    final response = await _get('/v0/me');
    return _decode(response, BangumiUser.fromJson);
  }

  @override
  Future<List<BangumiSubject>> searchSubjects(
    String keyword, {
    bool includeMagazines = false,
  }) async {
    final response = await _post(
      '/v0/search/subjects',
      {
        'keyword': keyword,
        'sort': 'match',
        'filter': {
          'type': [1],
        },
      },
      queryParameters: const {'limit': 20},
    );
    final data = _decode<Map<String, dynamic>>(
      response,
      (json) => json,
    )['data'];
    if (data == null) {
      return [];
    }
    if (data is! List) {
      throw _invalidResponse(response);
    }
    final subjects = <BangumiSubject>[];
    for (final item in data) {
      if (item is! Map) {
        continue;
      }
      try {
        final subject = BangumiSubject.fromJson(_jsonMap(item));
        final platform = subject.platform?.trim();
        if (platform == null ||
            platform == '漫画' ||
            (includeMagazines && _magazinePlatforms.contains(platform))) {
          subjects.add(subject);
        }
      } catch (_) {
        // A malformed item should not hide other search results.
      }
    }
    return subjects;
  }

  @override
  Future<BangumiSubject> getSubject(int subjectId) async {
    final response = await _get('/v0/subjects/$subjectId');
    return _decode(response, BangumiSubject.fromJson);
  }

  @override
  Future<List<BangumiSubjectPerson>> getSubjectPersons(int subjectId) async {
    final response = await _get('/v0/subjects/$subjectId/persons');
    final data = response.data;
    if (data is! List) {
      throw _invalidResponse(response);
    }
    final persons = <BangumiSubjectPerson>[];
    for (final item in data) {
      if (item is! Map) continue;
      try {
        final person = BangumiSubjectPerson.fromJson(_jsonMap(item));
        if (person.name.trim().isNotEmpty &&
            person.relation.trim().isNotEmpty) {
          persons.add(person);
        }
      } catch (_) {
        // A malformed credit should not hide other subject credits.
      }
    }
    return persons;
  }

  @override
  Future<BangumiCollection?> getCollection(
    String username,
    int subjectId,
  ) async {
    final response = await _request(
      'GET',
      '/v0/users/${Uri.encodeComponent(username)}/collections/$subjectId',
      allowNotFound: true,
    );
    if (response.statusCode == 404) {
      return null;
    }
    return _decode(response, BangumiCollection.fromJson);
  }

  @override
  Future<void> createCollection(
    int subjectId,
    Map<String, dynamic> fields,
  ) async {
    await _post('/v0/users/-/collections/$subjectId', fields);
  }

  @override
  Future<void> patchCollection(
    int subjectId,
    Map<String, dynamic> fields,
  ) async {
    await _request('PATCH', '/v0/users/-/collections/$subjectId', data: fields);
  }

  Future<Response<dynamic>> _get(String path) => _request('GET', path);

  Future<Response<dynamic>> _post(
    String path,
    Object data, {
    Map<String, dynamic>? queryParameters,
  }) => _request('POST', path, data: data, queryParameters: queryParameters);

  Future<Response<dynamic>> _request(
    String method,
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    bool allowNotFound = false,
  }) async {
    final Response<dynamic> response;
    // 接收超时只约束响应流，首个响应头迟迟未到时也要中断底层请求。
    final scope = RequestScope(
      parent: RequestScope.current,
      timeout: const Duration(seconds: 15),
    );
    try {
      response = await scope.run(
        () => _dio.request<dynamic>(
          path,
          cancelToken: scope.cancelToken,
          data: data,
          queryParameters: queryParameters,
          options: Options(
            method: method,
            headers: {
              'Authorization': 'Bearer $_token',
              'Accept': 'application/json',
            },
            validateStatus: (_) => true,
            extra: {
              'maskHeadersInLog': ['Authorization'],
            },
          ),
        ),
      );
    } on TimeoutException {
      throw BangumiApiException.timeout;
    } on DioException catch (error) {
      if (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.sendTimeout ||
          error.type == DioExceptionType.receiveTimeout) {
        throw BangumiApiException.timeout;
      }
      throw BangumiApiException(null, _transportMessage(error));
    } finally {
      scope.dispose();
    }

    final statusCode = response.statusCode;
    final body = response.data;
    final isWebPage = body is String && body.trimLeft().startsWith('<');
    // 部分镜像用 HTTP 200 返回网关错误页，不能当作有效的 API 响应。
    if (statusCode == 504 ||
        isWebPage &&
            RegExp(r'<title>\s*504\b', caseSensitive: false).hasMatch(body)) {
      throw const BangumiApiException(
        504,
        'Bangumi gateway timed out (504). Retry or switch servers in Settings → Bangumi → Website list.',
      );
    }
    if (statusCode != null && statusCode >= 200 && statusCode < 300) {
      if (isWebPage) throw _invalidResponse(response);
      return response;
    }
    if (allowNotFound && statusCode == 404) {
      return response;
    }
    throw BangumiApiException(statusCode, _errorMessage(response));
  }

  static Map<String, dynamic> _jsonMap(Object? data) {
    if (data == null ||
        (data is String && data.isEmpty) ||
        (data is List<int> && data.isEmpty)) {
      return const {};
    }
    return Map<String, dynamic>.from(data as Map);
  }

  static T _decode<T>(
    Response<dynamic> response,
    T Function(Map<String, dynamic>) decoder,
  ) {
    try {
      return decoder(_jsonMap(response.data));
    } on BangumiApiException {
      rethrow;
    } catch (_) {
      throw _invalidResponse(response);
    }
  }

  static BangumiApiException _invalidResponse(Response<dynamic> response) =>
      BangumiApiException(response.statusCode, 'Invalid Bangumi response');

  static String _errorMessage(Response<dynamic> response) {
    final data = response.data;
    if (data is Map) {
      for (final key in ['title', 'description', 'details']) {
        final value = data[key];
        if (value is String && value.trim().isNotEmpty) {
          return value;
        }
      }
    }
    return 'HTTP ${response.statusCode}';
  }

  static String _transportMessage(DioException error) {
    final message = error.message;
    if (message != null && message.isNotEmpty) {
      return message;
    }
    return error.error?.toString() ?? 'Network request failed';
  }
}
