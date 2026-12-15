import 'dart:typed_data';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:venera_plus/network/app_dio.dart';

class NetworkCache {
  final Uri uri;

  final Map<String, dynamic> requestHeaders;

  final Map<String, List<String>> responseHeaders;

  final Object? data;

  final DateTime time;

  final int size;

  final int statusCode;

  const NetworkCache({
    required this.uri,
    required this.requestHeaders,
    required this.responseHeaders,
    required this.data,
    required this.time,
    required this.size,
    this.statusCode = 200,
  });
}

class NetworkCacheManager extends Interceptor {
  NetworkCacheManager._() : _headClient = null;

  @visibleForTesting
  NetworkCacheManager.forTesting(this._headClient);

  final Dio? _headClient;

  static final NetworkCacheManager instance = NetworkCacheManager._();

  factory NetworkCacheManager() => instance;

  static const _requestGeneration = 'venera.networkCache.startGeneration';
  int _generation = 0;
  final _cache = <Uri, ({NetworkCache entry, int generation})>{};

  int size = 0;

  NetworkCache? getCache(Uri uri) {
    return _cache[uri]?.entry;
  }

  static const _maxCacheSize = 10 * 1024 * 1024;

  void setCache(NetworkCache cache) {
    removeCache(cache.uri);
    if (cache.size > _maxCacheSize) {
      return;
    }
    while (_cache.isNotEmpty && size + cache.size > _maxCacheSize) {
      removeCache(_cache.keys.first);
    }
    _cache[cache.uri] = (entry: cache, generation: ++_generation);
    size += cache.size;
  }

  void removeCache(Uri uri) {
    final removed = _cache.remove(uri);
    if (removed != null) size -= removed.entry.size;
  }

  void _invalidateIfUnchanged(RequestOptions options) {
    final start = options.extra[_requestGeneration];
    final existing = _cache[options.uri];
    // Another request may have refreshed this URI while this one was in flight.
    if (existing != null && start is int && existing.generation <= start) {
      removeCache(options.uri);
    }
  }

  void clear() {
    _cache.clear();
    size = 0;
  }

  @override
  void onError(DioException err, ErrorInterceptorHandler handler) {
    final statusCode = err.response?.statusCode;
    if (err.requestOptions.method == "GET" &&
        statusCode != null &&
        statusCode != 200) {
      _invalidateIfUnchanged(err.requestOptions);
    }
    return handler.next(err);
  }

  @override
  void onRequest(
    RequestOptions options,
    RequestInterceptorHandler handler,
  ) async {
    if (options.method != "GET") {
      return handler.next(options);
    }
    options.extra = {...options.extra, _requestGeneration: _generation};
    var cache = getCache(options.uri);
    if (cache == null ||
        !compareHeaders(options.headers, cache.requestHeaders)) {
      if (options.headers['cache-time'] != null) {
        options.headers.remove('cache-time');
      }
      return handler.next(options);
    } else {
      if (options.headers['cache-time'] == 'no') {
        options.headers.remove('cache-time');
        removeCache(options.uri);
        return handler.next(options);
      }
    }
    var time = DateTime.now();
    var diff = time.difference(cache.time);
    if (options.headers['cache-time'] == 'long' &&
        diff < const Duration(hours: 6)) {
      return handler.resolve(
        Response(
          requestOptions: options,
          data: cache.data,
          headers: Headers.fromMap(cache.responseHeaders)
            ..set('venera-cache', 'true'),
          statusCode: cache.statusCode,
        ),
      );
    } else if (diff < const Duration(seconds: 5)) {
      return handler.resolve(
        Response(
          requestOptions: options,
          data: cache.data,
          headers: Headers.fromMap(cache.responseHeaders)
            ..set('venera-cache', 'true'),
          statusCode: cache.statusCode,
        ),
      );
    } else if (diff < const Duration(hours: 2)) {
      var o = options.copyWith(method: "HEAD");
      var dio = _headClient ?? AppDio();
      var response = await dio.fetch(o);
      if (response.statusCode == 200 &&
          compareHeaders(cache.responseHeaders, response.headers.map)) {
        return handler.resolve(
          Response(
            requestOptions: options,
            data: cache.data,
            headers: Headers.fromMap(cache.responseHeaders)
              ..set('venera-cache', 'true'),
            statusCode: cache.statusCode,
          ),
        );
      }
    }
    _invalidateIfUnchanged(options);
    handler.next(options);
  }

  static bool compareHeaders(Map<String, dynamic> a, Map<String, dynamic> b) {
    a = Map.from(a);
    b = Map.from(b);
    const shouldIgnore = [
      'cache-time',
      'prevent-parallel',
      'date',
      'x-varnish',
      'cf-ray',
      'connection',
      'vary',
      'content-encoding',
      'report-to',
      'server-timing',
      'token',
      'set-cookie',
      'cf-cache-status',
      'cf-request-id',
      'cf-ray',
      'authorization',
    ];
    for (var key in shouldIgnore) {
      a.remove(key);
      b.remove(key);
    }
    if (a.length != b.length) {
      return false;
    }
    for (var key in a.keys) {
      if (a[key] is List && b[key] is List) {
        if (a[key].length != b[key].length) {
          return false;
        }
        for (var i = 0; i < a[key].length; i++) {
          if (a[key][i] != b[key][i]) {
            return false;
          }
        }
      } else if (a[key] != b[key]) {
        return false;
      }
    }
    return true;
  }

  @override
  void onResponse(
    Response<dynamic> response,
    ResponseInterceptorHandler handler,
  ) {
    if (response.requestOptions.method != "GET") {
      return handler.next(response);
    }
    final statusCode = response.statusCode;
    if (statusCode != 200 || isMalformedExpectedJsonResponse(response)) {
      _invalidateIfUnchanged(response.requestOptions);
      return handler.next(response);
    }
    var size = _calculateSize(response.data);
    if (size != null && size < 1024 * 1024 && size > 0) {
      var cache = NetworkCache(
        uri: response.requestOptions.uri,
        requestHeaders: response.requestOptions.headers,
        responseHeaders: Map.from(response.headers.map),
        data: response.data,
        time: DateTime.now(),
        size: size,
        statusCode: statusCode!,
      );
      setCache(cache);
    }
    handler.next(response);
  }

  static int? _calculateSize(Object? data) {
    if (data == null) {
      return 0;
    }
    if (data is List<int>) {
      return data.length;
    }
    if (data is Uint8List) {
      return data.length;
    }
    if (data is String) {
      if (data.trim().isEmpty) {
        return 0;
      }
      if (data.length < 512 && data.contains("IP address")) {
        return 0;
      }
      return data.length * 4;
    }
    if (data is Map) {
      return data.toString().length * 4;
    }
    return null;
  }
}
