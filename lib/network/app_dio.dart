import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show protected;
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:rhttp/rhttp.dart' as rhttp;
// rhttp 只公开了静态 DNS 的工厂构造函数。
// ignore: implementation_imports
import 'package:rhttp/src/model/settings.dart' show StaticDnsSettings;
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/log_redaction.dart'
    show logRedactionMask;
import 'package:venera_plus/network/cache.dart';
import 'package:venera_plus/network/proxy.dart';

import '../foundation/app.dart';
import 'cloudflare.dart';
import 'image_http3_fallback.dart';
import 'image_connection_pool.dart';
import 'cookie_jar.dart';

export 'package:dio/dio.dart';

bool isMalformedExpectedJsonResponse(Response<dynamic> response) {
  final statusCode = response.statusCode;
  if (statusCode == 204 || statusCode == 205) {
    return false;
  }

  final requestHeaders = response.requestOptions.headers;
  final accept = requestHeaders.entries
      .where((entry) => entry.key.toLowerCase() == 'accept')
      .map((entry) => entry.value.toString())
      .join(',')
      .toLowerCase();
  final contentType = response.headers
      .value(Headers.contentTypeHeader)
      ?.toLowerCase();
  final expectsJson =
      accept.contains('json') ||
      (contentType?.contains('json') ?? false) ||
      response.requestOptions.uri.path.toLowerCase().endsWith('.json');
  if (!expectsJson) {
    return false;
  }

  final data = response.data;
  if (data is Map || data is num || data is bool) {
    return false;
  }
  if (data is List && data is! List<int>) {
    return false;
  }

  try {
    final String text;
    if (data is String) {
      text = data;
    } else if (data is List<int>) {
      text = utf8.decode(data, allowMalformed: false);
    } else {
      return true;
    }
    jsonDecode(text);
    return false;
  } catch (_) {
    return true;
  }
}

class MyLogInterceptor extends Interceptor {
  static const String _redacted = logRedactionMask;

  static const Set<String> _sensitiveHeaderNames = {
    'authorization',
    'proxyauthorization',
    'cookie',
    'setcookie',
    'xapikey',
    'apikey',
    'xauthtoken',
    'xaccesstoken',
    'xid',
  };

  static const Set<String> _sensitiveFieldNames = {
    'token',
    'accesstoken',
    'refreshtoken',
    'idtoken',
    'password',
    'passwd',
    'pwd',
    'secret',
    'clientsecret',
    'authorization',
    'cookie',
    'session',
    'sessionid',
    'deviceid',
    'apikey',
    'xapikey',
  };

  static const Set<String> _sensitiveQueryNames = {
    'token',
    'accesstoken',
    'refreshtoken',
    'idtoken',
    'apikey',
    'xapikey',
    'key',
    'auth',
    'signature',
    'sig',
    'password',
    'passwd',
    'pwd',
    'secret',
    'clientsecret',
    'session',
    'sessionid',
  };

  static final RegExp _jwtCandidatePattern = RegExp(
    r'[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+',
  );

  static String _normalizeSensitiveName(String name) {
    return name.toLowerCase().replaceAll('_', '').replaceAll('-', '');
  }

  static Iterable<String> _getExtraMaskedHeaders(RequestOptions options) {
    final value = options.extra['maskHeadersInLog'];
    if (value is String) {
      return [value];
    }
    if (value is Iterable) {
      return value.map((e) => e.toString());
    }
    return const <String>[];
  }

  static bool _shouldMaskData(RequestOptions options) {
    return options.extra['maskDataInLog'] == true;
  }

  static bool _looksLikeJwt(String value) {
    final trimmed = value.trim();
    final parts = trimmed.split('.');
    if (parts.length != 3 || parts.any((part) => part.isEmpty)) {
      return false;
    }

    final base64UrlRegex = RegExp(r'^[A-Za-z0-9_-]+$');
    if (!parts.every((part) => base64UrlRegex.hasMatch(part))) {
      return false;
    }

    try {
      final headerBytes = base64Url.decode(base64Url.normalize(parts[0]));
      final headerJson = jsonDecode(utf8.decode(headerBytes));
      if (headerJson is! Map) {
        return false;
      }
      return headerJson.containsKey('alg') || headerJson['typ'] == 'JWT';
    } catch (_) {
      return false;
    }
  }

  static String _sanitizeString(String value) {
    if (_looksLikeJwt(value)) {
      return _redacted;
    }
    var result = value;
    result = result.replaceAll(
      RegExp(r'Bearer\s+[A-Za-z0-9._~+/=-]+', caseSensitive: false),
      'Bearer $_redacted',
    );
    result = result.replaceAllMapped(_jwtCandidatePattern, (match) {
      final candidate = match.group(0)!;
      return _looksLikeJwt(candidate) ? _redacted : candidate;
    });
    return result;
  }

  static Uri _sanitizeUri(Uri uri) {
    if (uri.queryParameters.isEmpty) {
      return uri;
    }
    final sanitized = <String, dynamic>{};
    uri.queryParametersAll.forEach((key, values) {
      if (_sensitiveQueryNames.contains(_normalizeSensitiveName(key))) {
        sanitized[key] = values.map((_) => _redacted).toList();
      } else {
        sanitized[key] = values.map((v) => _sanitizeString(v)).toList();
      }
    });
    return uri.replace(queryParameters: sanitized);
  }

  static Map<String, dynamic> _sanitizeHeaders(
    Map<dynamic, dynamic> headers, {
    Iterable<String> extraMaskedHeaders = const [],
  }) {
    final maskedNames = <String>{
      ..._sensitiveHeaderNames,
      ...extraMaskedHeaders.map(_normalizeSensitiveName),
    };

    final result = <String, dynamic>{};
    headers.forEach((rawKey, rawValue) {
      final key = rawKey.toString();
      final normalizedKey = _normalizeSensitiveName(key);
      if (maskedNames.contains(normalizedKey)) {
        result[key] = _redacted;
      } else if (rawValue is List) {
        result[key] = rawValue
            .map((item) => _sanitizeString(item.toString()))
            .toList();
      } else if (rawValue is String) {
        result[key] = _sanitizeString(rawValue);
      } else {
        result[key] = rawValue;
      }
    });
    return result;
  }

  static Object? _sanitizeData(Object? data) {
    if (data == null) {
      return null;
    }

    if (data is FormData) {
      return {
        'fields': [
          for (final field in data.fields)
            {
              'name': field.key,
              'value':
                  _sensitiveFieldNames.contains(
                    _normalizeSensitiveName(field.key),
                  )
                  ? _redacted
                  : _sanitizeData(field.value),
            },
        ],
        'files': [
          for (final file in data.files)
            {
              'field': file.key,
              'filename': file.value.filename,
              'length': file.value.length,
              'contentType': file.value.contentType?.toString(),
            },
        ],
      };
    }

    if (data is List<int>) {
      try {
        final decoded = utf8.decode(data, allowMalformed: false);
        return _sanitizeData(decoded);
      } catch (_) {
        return '<Bytes: length=${data.length}>';
      }
    }

    if (data is Map) {
      final result = <Object?, Object?>{};
      for (final entry in data.entries) {
        final key = entry.key;
        final normalizedKey = _normalizeSensitiveName(key.toString());

        if (_sensitiveFieldNames.contains(normalizedKey)) {
          result[key] = _redacted;
        } else {
          result[key] = _sanitizeData(entry.value);
        }
      }
      return result;
    }

    if (data is List) {
      return data.map(_sanitizeData).toList();
    }

    if (data is String) {
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map || decoded is List) {
          return jsonEncode(_sanitizeData(decoded));
        }
      } catch (_) {
        // Not JSON string, fall through to sanitize string
      }
      return _sanitizeString(data);
    }

    return data;
  }

  static const errorMessages = <int, String>{
    400: "The Request is invalid.",
    401: "The Request is unauthorized.",
    403: "No permission to access the resource. Check your account or network.",
    404: "Not found.",
    429: "Too many requests. Please try again later.",
  };

  String _getStatusCodeInfo(int? statusCode) {
    if (statusCode != null && statusCode >= 500) {
      return "This is server-side error, please try again later. "
          "Do not report this issue.";
    } else {
      return errorMessages[statusCode] ?? "";
    }
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final request = err.requestOptions;
    if (err is CloudflareException ||
        request.extra['allowImageHttp3Fallback'] == true) {
      Log.error('Network', 'Image request: ${imageFailureSummary(err)}');
      handler.next(err);
      return;
    }

    final safeRequestHeaders = _sanitizeHeaders(
      request.headers,
      extraMaskedHeaders: _getExtraMaskedHeaders(request),
    );

    final safeRequestData = _shouldMaskData(request)
        ? _redacted
        : _sanitizeData(request.data);

    final safeResponseHeaders = err.response == null
        ? null
        : _sanitizeHeaders(
            err.response!.headers.map.map(
              (key, value) => MapEntry(
                key.toLowerCase(),
                value.length == 1 ? value.first : value.toString(),
              ),
            ),
            extraMaskedHeaders: _getExtraMaskedHeaders(request),
          );

    final safeResponseData = err.response == null
        ? null
        : _shouldMaskData(request)
        ? _redacted
        : _sanitizeData(err.response?.data);

    Log.error(
      'Network',
      '${request.method} ${_sanitizeUri(request.uri)}\n'
          'status: ${err.response?.statusCode}\n'
          'type: ${err.type}\n'
          'message: ${_sanitizeString(err.message ?? '')}\n'
          'request headers:\n$safeRequestHeaders\n'
          'request data:\n$safeRequestData\n'
          'response headers:\n$safeResponseHeaders\n'
          'response data:\n$safeResponseData',
    );

    switch (err.type) {
      case DioExceptionType.badResponse:
        var statusCode = err.response?.statusCode;
        if (statusCode != null) {
          err = err.copyWith(
            message:
                "Invalid Status Code: $statusCode. "
                "${_getStatusCodeInfo(statusCode)}",
          );
        }
      case DioExceptionType.connectionTimeout:
        err = err.copyWith(message: "Connection Timeout");
      case DioExceptionType.receiveTimeout:
        err = err.copyWith(
          message:
              "Receive Timeout: "
              "This indicates that the server is too busy to respond",
        );
      case DioExceptionType.unknown:
        if (err.toString().contains("Connection terminated during handshake")) {
          err = err.copyWith(
            message:
                "Connection terminated during handshake: "
                "This may be caused by the firewall blocking the connection "
                "or your requests are too frequent.",
          );
        } else if (err.toString().contains("Connection reset by peer")) {
          err = err.copyWith(
            message:
                "Connection reset by peer: "
                "The error is unrelated to app, please check your network.",
          );
        }
      default:
        {}
    }
    handler.next(err);
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    final requestOptions = response.requestOptions;
    if (requestOptions.extra['allowImageHttp3Fallback'] == true) {
      handler.next(response);
      return;
    }

    final safeHeaders = _sanitizeHeaders(
      response.headers.map.map(
        (key, value) => MapEntry(
          key.toLowerCase(),
          value.length == 1 ? value.first : value.toString(),
        ),
      ),
      extraMaskedHeaders: _getExtraMaskedHeaders(requestOptions),
    );

    final safeData = _shouldMaskData(requestOptions)
        ? _redacted
        : _sanitizeData(response.data);

    Log.addLog(
      (response.statusCode != null && response.statusCode! < 400)
          ? LogLevel.info
          : LogLevel.error,
      'Network',
      'Response ${_sanitizeUri(response.realUri)} ${response.statusCode}\n'
          'headers:\n$safeHeaders\n$safeData',
    );
    handler.next(response);
  }

  @override
  void onRequest(RequestOptions options, RequestInterceptorHandler handler) {
    if (options.extra['allowImageHttp3Fallback'] == true) {
      options.connectTimeout ??= const Duration(seconds: 15);
      options.receiveTimeout ??= const Duration(seconds: 15);
      options.sendTimeout ??= const Duration(seconds: 15);
      handler.next(options);
      return;
    }
    final extraMaskedHeaders = _getExtraMaskedHeaders(options);

    final safeHeaders = _sanitizeHeaders(
      options.headers,
      extraMaskedHeaders: extraMaskedHeaders,
    );

    final Object? safeData;
    if (_shouldMaskData(options)) {
      safeData = _redacted;
    } else {
      safeData = _sanitizeData(options.data);
    }

    Log.info(
      'Network',
      '${options.method} ${_sanitizeUri(options.uri)}\n'
          'headers:\n$safeHeaders\n'
          'data:\n$safeData',
    );

    options.connectTimeout = const Duration(seconds: 15);
    options.receiveTimeout = const Duration(seconds: 15);
    options.sendTimeout = const Duration(seconds: 15);
    handler.next(options);
  }
}

class AppDio with DioMixin {
  AppDio([BaseOptions? options]) : this._(options, RHttpAdapter());

  /// 仅在当前 JS 引擎内复用底层连接，Cookie 和缓存仍走普通请求的拦截器。
  AppDio.forJs()
    : this._(
        BaseOptions(
          responseType: ResponseType.plain,
          validateStatus: (status) => true,
        ),
        RHttpAdapter(reuseConnections: true),
      );

  AppDio.forImages(BaseOptions options, {required String? imageSource})
    : this._(options, RHttpAdapter(imageSource: imageSource));

  /// 网盘直链只使用链接自带的凭据，隔离全局 Cookie、响应缓存和日志。
  AppDio.forRemoteStorage() {
    const timeout = Duration(seconds: 15);
    options = BaseOptions(
      connectTimeout: timeout,
      receiveTimeout: timeout,
      sendTimeout: timeout,
    );
    httpClientAdapter = RHttpAdapter(reuseConnections: true);
  }

  AppDio._(BaseOptions? options, RHttpAdapter adapter) {
    this.options = options ?? BaseOptions();
    httpClientAdapter = adapter;
    if (App.isInitialized) {
      interceptors.add(
        CookieManagerSql.dynamic(() => SingleInstanceCookieJar.instance),
      );
      interceptors.add(NetworkCacheManager());
      interceptors.add(CloudflareInterceptor());
      interceptors.add(MyLogInterceptor());
    }
  }

  static final Map<String, Future<void>> _requestTails = {};

  @override
  Future<Response<T>> request<T>(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    CancelToken? cancelToken,
    Options? options,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
  }) async {
    Completer<void>? requestCompleter;
    if (options?.headers?['prevent-parallel'] == 'true') {
      final previousRequest = _requestTails[path];
      requestCompleter = Completer<void>();
      _requestTails[path] = requestCompleter.future;
      options!.headers!.remove('prevent-parallel');
      if (previousRequest != null) {
        await previousRequest;
      }
    }
    try {
      return await super.request<T>(
        path,
        data: data,
        queryParameters: queryParameters,
        cancelToken: cancelToken,
        options: options,
        onSendProgress: onSendProgress,
        onReceiveProgress: onReceiveProgress,
      );
    } finally {
      if (requestCompleter != null) {
        if (identical(_requestTails[path], requestCompleter.future)) {
          _requestTails.remove(path);
        }
        requestCompleter.complete();
      }
    }
  }
}

class _ReusableClient {
  _ReusableClient(this.settingsKey, this.creating);

  final Object settingsKey;
  Future<rhttp.RhttpClient>? creating;
  rhttp.RhttpClient? client;
  int borrowers = 0;
}

class RHttpAdapter implements HttpClientAdapter {
  RHttpAdapter({
    this.reuseConnections = false,
    this.imageSource,
    ImageConnectionPool? imagePool,
  }) : _imagePool = imagePool ?? ImageConnectionPool.shared;

  final String? imageSource;
  final ImageConnectionPool _imagePool;
  final bool reuseConnections;
  _ReusableClient? _session;
  final _uploads = <_RHttpResponseStream>{};
  bool? _closeForce;

  Future<rhttp.ClientSettings> get settings async {
    var proxy = await getProxy();

    return rhttp.ClientSettings(
      proxySettings: proxy == null
          ? const rhttp.ProxySettings.noProxy()
          : rhttp.ProxySettings.proxy(proxy),
      redirectSettings: const rhttp.RedirectSettings.limited(5),
      timeoutSettings: const rhttp.TimeoutSettings(
        connectTimeout: Duration(seconds: 15),
        keepAliveTimeout: Duration(seconds: 60),
        keepAlivePing: Duration(seconds: 30),
      ),
      throwOnStatusCode: false,
      dnsSettings: rhttp.DnsSettings.static(overrides: _getOverrides()),
      tlsSettings: rhttp.TlsSettings(
        sni: appdata.settings['sni'] != false,
        verifyCertificates: appdata.settings['ignoreBadCertificate'] != true,
      ),
    );
  }

  static Map<String, List<String>> _getOverrides() {
    if (!appdata.settings['enableDnsOverrides'] == true) {
      return {};
    }
    var config = appdata.settings["dnsOverrides"];
    var result = <String, List<String>>{};
    if (config is Map) {
      for (var entry in config.entries) {
        if (entry.key is String && entry.value is String) {
          result[entry.key] = [entry.value];
        }
      }
    }
    return result;
  }

  @override
  void close({bool force = false}) {
    if (_closeForce != null) return;
    _closeForce = force;
    final session = _session;
    _session = null;
    if (force) {
      for (final transfer in _uploads) {
        unawaited(transfer.cancel());
      }
    }
    if (session != null && session.borrowers == 0) {
      session.client?.dispose(cancelRunningRequests: force);
    }
  }

  @protected
  Future<rhttp.RhttpClient> createReusableClient(
    rhttp.ClientSettings configured,
  ) => rhttp.RhttpClient.create(settings: configured);

  @protected
  rhttp.CancelToken createCancelToken() => rhttp.CancelToken();

  Future<rhttp.HttpResponse> _sendConfigured(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    _RHttpResponseStream transfer,
    rhttp.ClientSettings configured,
  ) async {
    if (reuseConnections) {
      if (_closeForce != null) throw StateError('HTTP 会话已关闭');
      final proxy = configured.proxySettings;
      final dns = configured.dnsSettings;
      final tls = configured.tlsSettings;
      // 与 settings 中可动态调整的选项同步，避免新请求沿用旧连接策略。
      final key = (
        proxy: proxy is rhttp.StaticProxy
            ? (proxy.url, proxy.condition)
            : proxy,
        dns: dns is StaticDnsSettings
            ? (jsonEncode(dns.overrides), dns.fallback)
            : dns,
        sni: tls?.sni,
        verify: tls?.verifyCertificates,
        version: configured.httpVersionPref,
      );
      var session = _session;
      if (session == null || session.settingsKey != key) {
        final next = _ReusableClient(key, createReusableClient(configured));
        if (session != null && session.borrowers == 0) {
          session.client?.dispose();
        }
        session = _session = next;
      }
      session.borrowers++;
      try {
        var client = session.client;
        if (client == null) {
          try {
            client = await session.creating!;
          } catch (_) {
            if (identical(session, _session)) _session = null;
            rethrow;
          }
          session.client = client;
          // 初始化结束后不再保留首个请求的 Zone 和取消作用域。
          session.creating = null;
          if (_closeForce != null) throw StateError('HTTP 会话已关闭');
        }
        final pending = client.request(
          cancelToken: transfer.startNative(options),
          method: rhttp.HttpMethod(options.method),
          url: options.uri.toString(),
          expectBody: rhttp.HttpExpectBody.stream,
          body: requestStream == null
              ? null
              : rhttp.HttpBody.stream(requestStream),
          headers: rhttp.HttpHeaders.rawMap(
            Map.fromEntries(
              options.headers.entries.map(
                (e) => MapEntry(e.key, e.value.toString().trim()),
              ),
            ),
          ),
        );
        // 无请求体时 Rust 已同步取得独立引用。上传会先异步创建数据流，
        // 在拿到响应头之前不能释放 Dart 侧的客户端引用。
        if (requestStream == null) return pending;
        _uploads.add(transfer);
        return await pending;
      } finally {
        if (requestStream != null) _uploads.remove(transfer);
        if (--session.borrowers == 0 && !identical(session, _session)) {
          session.client?.dispose(cancelRunningRequests: _closeForce == true);
        }
      }
    }
    return performRequest(
      options,
      requestStream,
      transfer.startNative(options),
      configured,
    );
  }

  @protected
  Future<rhttp.HttpResponse> performRequest(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    rhttp.CancelToken cancelToken,
    rhttp.ClientSettings configured,
  ) async {
    return rhttp.Rhttp.request(
      cancelToken: cancelToken,
      method: rhttp.HttpMethod(options.method),
      url: options.uri.toString(),
      settings: configured,
      expectBody: rhttp.HttpExpectBody.stream,
      body: requestStream == null ? null : rhttp.HttpBody.stream(requestStream),
      headers: rhttp.HttpHeaders.rawMap(
        Map.fromEntries(
          options.headers.entries.map(
            (e) => MapEntry(e.key, e.value.toString().trim()),
          ),
        ),
      ),
    );
  }

  Future<rhttp.HttpResponse> _sendImage(
    RequestOptions options,
    rhttp.ClientSettings configured,
    _RHttpResponseStream transfer,
    void Function() beginSend,
  ) async {
    // The header deadline also covers asynchronous pool creation. A token
    // which never reached rhttp has no native reference to cancel.
    final waiting = transfer.awaitingClient = Completer<void>();
    // Creation failures and timeouts are attempts too. The eventual send
    // spends this same attempt, even if the pool declines the request.
    beginSend();
    final lease = await _imagePool.acquire(
      source: imageSource,
      request: options,
      settings: configured,
      cancelSignal: waiting.future,
    );
    if (transfer.isCancelled ||
        options.cancelToken?.isCancelled == true ||
        _closeForce != null) {
      lease?.release();
      throw DioException.requestCancelled(
        requestOptions: options,
        reason: 'Image request cancelled',
      );
    }
    transfer.lease = lease;
    transfer.awaitingClient = null;
    if (lease == null) {
      return _sendConfigured(options, null, transfer, configured);
    }
    return lease.client.request(
      cancelToken: transfer.startNative(options),
      method: rhttp.HttpMethod(options.method),
      url: options.uri.toString(),
      expectBody: rhttp.HttpExpectBody.stream,
      headers: rhttp.HttpHeaders.rawMap({
        for (final entry in options.headers.entries)
          entry.key: entry.value.toString().trim(),
      }),
    );
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final ordinary =
        options.extra[imageHeaderTimeoutKey] is Duration &&
        options.method.toUpperCase() == 'GET' &&
        options.data == null &&
        requestStream == null &&
        !options.headers.keys.any((key) => key.toLowerCase() == 'range');
    if (!ordinary) return _fetchOnce(options, requestStream, cancelFuture);

    final budget = ImageRequestBudget.current;
    // Dio handles receiveTimeout as an idle timer after headers arrive.
    if ((options.receiveTimeout ?? Duration.zero) <= Duration.zero) {
      options.receiveTimeout = defaultImageHeaderTimeout;
    }
    var cancelled = false;
    final cancellation = cancelFuture?.then<void>((_) {
      cancelled = true;
    });
    for (var attempt = 0; ; attempt++) {
      if (cancelled || options.cancelToken?.isCancelled == true) {
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'Image request cancelled',
        );
      }
      try {
        return await _fetchOnce(
          options,
          null,
          cancelFuture,
          headerTimeout: imageHeaderTimeout(options),
          budget: budget,
        );
      } catch (error) {
        if (cancelled) {
          throw DioException.requestCancelled(
            requestOptions: options,
            reason: 'Image request cancelled',
          );
        }
        if (budget != null ||
            error is ImageHttp3FallbackFailure ||
            attempt >= 2 ||
            !isImageSendInterruption(error)) {
          rethrow;
        }
        final delay = Completer<void>();
        final timer = Timer(
          Duration(milliseconds: 250 << attempt),
          delay.complete,
        );
        try {
          await Future.any<void>([delay.future, ?cancellation]);
        } finally {
          timer.cancel();
        }
      }
    }
  }

  Future<ResponseBody> _fetchOnce(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture, {
    Duration? headerTimeout,
    ImageRequestBudget? budget,
  }) async {
    void beginSend() {
      if (budget?.tryConsume() == false) {
        throw DioException.connectionError(
          requestOptions: options,
          reason: 'No image attempts remaining',
        );
      }
    }

    if (options.headers['User-Agent'] == null &&
        options.headers['user-agent'] == null) {
      options.headers['User-Agent'] = "VeneraPlus/v${App.version}";
    }

    final allowFallback = options.extra['allowImageHttp3Fallback'] == true;
    var transfer = _RHttpResponseStream(
      createCancelToken(),
      image: allowFallback || headerTimeout != null,
    );
    var cancelled = false;
    if (cancelFuture != null) {
      unawaited(
        cancelFuture.then((_) {
          cancelled = true;
          return transfer.cancel();
        }),
      );
    }

    Future<rhttp.ClientSettings> resolveSettings() async {
      if (cancelFuture == null) return settings;
      final configured = await Future.any<rhttp.ClientSettings?>([
        settings,
        cancelFuture.then((_) => null),
      ]);
      if (configured == null) {
        throw DioException.requestCancelled(
          requestOptions: options,
          reason: 'Request cancelled before sending',
        );
      }
      return configured;
    }

    late rhttp.HttpResponse res;
    try {
      if (!allowFallback) {
        beginSend();
        final pending = resolveSettings().then(
          (configured) =>
              _sendConfigured(options, requestStream, transfer, configured),
        );
        res = headerTimeout == null
            ? await pending
            : await transfer.waitForHeaders(pending, options, headerTimeout);
      } else {
        var configured = await resolveSettings();
        final connect = options.connectTimeout;
        if (headerTimeout != null &&
            connect != null &&
            connect > Duration.zero) {
          final timeouts =
              configured.timeoutSettings ?? const rhttp.TimeoutSettings();
          final limit = timeouts.connectTimeout;
          if (limit == null || limit <= Duration.zero || connect < limit) {
            configured = configured.copyWith(
              timeoutSettings: timeouts.copyWith(connectTimeout: connect),
            );
          }
        }
        try {
          if (cancelled || options.cancelToken?.isCancelled == true) {
            throw DioException.requestCancelled(
              requestOptions: options,
              reason: 'Image request cancelled',
            );
          }
          if (headerTimeout != null &&
              imageSource != null &&
              !reuseConnections) {
            res = await transfer.waitForHeaders(
              _sendImage(options, configured, transfer, beginSend),
              options,
              headerTimeout,
            );
          } else {
            beginSend();
            final pending = _sendConfigured(
              options,
              requestStream,
              transfer,
              configured,
            );
            res = headerTimeout == null
                ? await pending
                : await transfer.waitForHeaders(
                    pending,
                    options,
                    headerTimeout,
                  );
          }
        } catch (originalError) {
          final eligible =
              !cancelled &&
              transfer.awaitingClient == null &&
              options.method.toUpperCase() == 'GET' &&
              options.uri.scheme == 'https' &&
              options.data == null &&
              requestStream == null &&
              configured.httpVersionPref == rhttp.HttpVersionPref.all &&
              configured.proxySettings == const rhttp.ProxySettings.noProxy() &&
              imageRequestBlock(originalError) == null &&
              isImageTlsConnectionInterruption(originalError);
          if (!eligible || budget?.exhausted == true) rethrow;
          final cleanup = transfer.cancel();
          if (headerTimeout != null && cancelFuture != null) {
            await Future.any<void>([cleanup, cancelFuture]);
          } else {
            await cleanup;
          }
          // The budget may have changed while the TCP request was released.
          // Keep the original connection error if there is no send left.
          if (cancelled ||
              transfer.cleanupError != null ||
              budget?.tryConsume() == false) {
            rethrow;
          }
          transfer = _RHttpResponseStream(createCancelToken(), image: true);
          try {
            res = await transfer.waitForHeaders(
              _sendConfigured(
                options,
                null,
                transfer,
                configured.copyWith(
                  httpVersionPref: rhttp.HttpVersionPref.http3,
                ),
              ),
              options,
              imageHttp3HeaderTimeout(options, configured),
            );
          } catch (fallbackError) {
            if (!transfer.isCancelled) await transfer.cancel();
            if (cancelled) {
              throw DioException.requestCancelled(
                requestOptions: options,
                reason: 'Image request cancelled',
              );
            }
            throw ImageHttp3FallbackFailure(
              originalError: originalError,
              fallbackError: fallbackError,
            );
          }
        }
      }
    } catch (_) {
      if (headerTimeout != null && !transfer.isCancelled) {
        unawaited(transfer.cancel());
      } else {
        transfer.finish();
      }
      rethrow;
    }
    if (res is! rhttp.HttpStreamResponse) {
      transfer.finish();
      throw Exception("Invalid response type: ${res.runtimeType}");
    }
    // Timed requests attach atomically when their headers arrive. Other
    // responses also need a listener before Dio can reject their status.
    if (!transfer.handlesHeaders) {
      try {
        transfer.attach(res.body);
      } catch (_) {
        unawaited(transfer.cancel());
        rethrow;
      }
    }
    if (transfer.isCancelled) {
      throw DioException.requestCancelled(
        requestOptions: options,
        reason: 'Request cancelled before the response was delivered',
      );
    }
    final headers = <String, List<String>>{};
    for (final entry in res.headers) {
      final key = entry.$1.toLowerCase();
      headers[key] ??= [];
      headers[key]!.add(entry.$2);
    }
    return ResponseBody(
      transfer.stream,
      res.statusCode,
      statusMessage: _getStatusMessage(res.statusCode),
      isRedirect: false,
      headers: headers,
      onClose: () => unawaited(transfer.cancel()),
    );
  }

  static String _getStatusMessage(int statusCode) {
    return switch (statusCode) {
      200 => "OK",
      201 => "Created",
      202 => "Accepted",
      204 => "No Content",
      206 => "Partial Content",
      301 => "Moved Permanently",
      302 => "Found",
      400 => "Invalid Status Code 400: The Request is invalid.",
      401 => "Invalid Status Code 401: The Request is unauthorized.",
      403 =>
        "Invalid Status Code 403: No permission to access the resource. Check your account or network.",
      404 => "Invalid Status Code 404: Not found.",
      429 =>
        "Invalid Status Code 429: Too many requests. Please try again later.",
      _ => "Invalid Status Code $statusCode",
    };
  }
}

class _RHttpResponseStream {
  _RHttpResponseStream(this.cancelToken, {required this.image}) {
    _controller = StreamController<Uint8List>(
      onListen: () => _subscription?.resume(),
      onPause: () => _subscription?.pause(),
      onResume: () => _subscription?.resume(),
      onCancel: cancel,
    );
  }

  final rhttp.CancelToken cancelToken;
  bool _sentToNative = false;

  // An unbound rhttp token waits forever for its first native reference.
  // Only hand it out after settings and client acquisition have completed.
  rhttp.CancelToken startNative(RequestOptions options) {
    if (_cancelled || options.cancelToken?.isCancelled == true) {
      throw DioException.requestCancelled(
        requestOptions: options,
        reason: 'Request cancelled before sending',
      );
    }
    _sentToNative = true;
    return cancelToken;
  }

  final bool image;
  Completer<void>? awaitingClient;
  ImageConnectionLease? lease;
  void Function()? _cancelHeaders;
  Future<void>? _headerCleanup;
  bool get handlesHeaders => _headerCleanup != null;

  void _release() {
    lease?.release();
    lease = null;
  }

  Future<rhttp.HttpResponse> waitForHeaders(
    Future<rhttp.HttpResponse> pending,
    RequestOptions options,
    Duration timeout,
  ) async {
    final headers = Completer<rhttp.HttpResponse>();
    _cancelHeaders = () {
      if (!headers.isCompleted) {
        headers.completeError(
          DioException.requestCancelled(
            requestOptions: options,
            reason: 'Image request cancelled',
          ),
        );
      }
    };
    final timer = Timer(timeout, () {
      if (headers.isCompleted) return;
      headers.completeError(
        DioException.receiveTimeout(requestOptions: options, timeout: timeout),
      );
      // Cleanup must not extend the deadline or cancel the caller's token.
      unawaited(cancel());
    });
    // The caller waits only for headers. A cancelled pooled transport keeps
    // its lease until the native result and any late body have settled.
    _headerCleanup = pending.then<void>(
      (response) async {
        if (headers.isCompleted) {
          if (response is rhttp.HttpStreamResponse) {
            await _guardCancellation(
              () => response.body
                  .listen(null, onError: (Object _, StackTrace _) {})
                  .cancel(),
            );
          }
          return;
        }
        try {
          // No gap between accepting the response and owning its stream:
          // cancellation may run before the caller resumes from its await.
          if (response is rhttp.HttpStreamResponse) attach(response.body);
          headers.complete(response);
        } catch (error, stack) {
          headers.completeError(error, stack);
        }
      },
      onError: (Object error, StackTrace stack) {
        if (!headers.isCompleted) headers.completeError(error, stack);
      },
    );
    try {
      return await headers.future;
    } finally {
      timer.cancel();
      _cancelHeaders = null;
    }
  }

  late final StreamController<Uint8List> _controller;
  StreamSubscription<Uint8List>? _subscription;
  Future<void>? _cancellation;
  bool _finished = false;
  bool _cancelled = false;
  Object? cleanupError;

  Stream<Uint8List> get stream => _controller.stream;
  bool get isCancelled => _cancelled;

  void attach(Stream<Uint8List> source) {
    _subscription = source.listen(
      (bytes) {
        if (!_cancelled) _controller.add(bytes);
      },
      onError: (Object error, StackTrace stack) {
        if (!_cancelled) {
          _controller.addError(error, stack);
          if (lease != null) unawaited(cancel());
        }
      },
      onDone: finish,
    );
    // Keep the native error listener installed without buffering an unbounded
    // body while response interceptors or header validation are pending.
    _subscription!.pause();
    if (_cancelled) {
      unawaited(_cancelSubscription());
    }
  }

  void finish() {
    if (_cancelled || _finished) return;
    _finished = true;
    _release();
    unawaited(_controller.close());
  }

  Future<void> cancel() {
    if (_finished) return Future<void>.value();
    if (_cancelled) return _cancellation ?? Future<void>.value();
    _cancelled = true;
    _cancelHeaders?.call();
    awaitingClient?.complete();
    unawaited(_controller.close());
    // Both operations can fail asynchronously. In particular, cancelling FRB's
    // async* receive stream can return its pending STREAM_CANCEL_ERROR through
    // subscription.cancel(), outside the stream's onError handler.
    return _cancellation = Future.wait<void>([
      if (_sentToNative) _guardCancellation(cancelToken.cancel),
      if (lease != null && _headerCleanup != null) _headerCleanup!,
      _cancelSubscription(),
    ]).then((_) => _release());
  }

  Future<void> _cancelSubscription() async {
    final subscription = _subscription;
    _subscription = null;
    if (subscription != null) {
      await _guardCancellation(subscription.cancel);
    }
  }

  Future<void> _guardCancellation(Future<void> Function() cancel) async {
    try {
      await cancel();
    } catch (error, stack) {
      if (error is rhttp.RhttpCancelException ||
          (error is AnyhowException &&
              error.message.contains('STREAM_CANCEL_ERROR'))) {
        return;
      }
      // The consumer has already rejected or cancelled the response. Unexpected
      // cleanup failures remain visible; active body errors are forwarded above.
      Log.warning(
        'Network stream cleanup',
        image ? '${error.runtimeType}' : '$error\n$stack',
      );
      cleanupError = error;
    }
  }
}
