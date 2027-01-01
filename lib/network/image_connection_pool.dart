import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:dio/dio.dart' show RequestOptions;
import 'package:rhttp/rhttp.dart';
// rhttp 0.15.1 exposes the factories but not their concrete setting types.
// ignore: implementation_imports
import 'package:rhttp/src/model/settings.dart'
    show
        LimitedRedirects,
        NoProxy,
        NoRedirectSetting,
        StaticDnsSettings,
        TlsVersion;

typedef _Key = ({
  String source,
  String origin,
  String? proxy,
  String dns,
  bool sni,
  TlsVersion? minTls,
  TlsVersion? maxTls,
  HttpVersionPref version,
  int? redirects,
  bool followRedirects,
  int maxRedirects,
  Duration? timeout,
  Duration? connect,
  Duration? keepAlive,
  Duration? ping,
});

const _excludedHeaders = {
  'authorization',
  'proxy-authorization',
  'cookie',
  'host',
  'connection',
  'range',
};

/// Only the native transport is shared. Neither request metadata nor a Dio
/// interceptor/session belongs to an entry.
class ImageConnectionPool {
  ImageConnectionPool({
    this.capacity = 8,
    this.idle = const Duration(seconds: 30),
    Future<RhttpClient> Function(ClientSettings)? createClient,
  }) : assert(capacity > 0),
       _create = createClient ?? _createClient;

  // A request zone can hold a RemoteReadContext and cancellation token.
  // Never retain it in the shared pool's idle timers.
  static final shared = Zone.root.run(() => ImageConnectionPool());
  final _timerZone = Zone.current;
  final int capacity;
  final Duration idle;
  final Future<RhttpClient> Function(ClientSettings) _create;
  final _entries = <_Key, _Entry>{};

  static Future<RhttpClient> _createClient(ClientSettings settings) =>
      RhttpClient.create(settings: settings);

  static bool acceptsSource(String? source) =>
      source != null &&
      source.trim().isNotEmpty &&
      source != 'local' &&
      source != 'webdav_library' &&
      !source.startsWith('remote_library_');

  Future<ImageConnectionLease?> acquire({
    required String? source,
    required RequestOptions request,
    required ClientSettings settings,
    bool hasUpload = false,
    Future<void>? cancelSignal,
  }) {
    final config = _configuration(source, request, settings, hasUpload);
    if (config == null || capacity <= 0) return Future.value(null);
    return _borrow(config.$1, config.$2, cancelSignal);
  }

  Future<ImageConnectionLease?> _borrow(
    _Key key,
    ClientSettings settings,
    Future<void>? cancelSignal,
  ) async {
    // Reinsertion moves a hit to the most recently used end.
    final entry = _entries.remove(key) ?? _Entry(this, key);
    _entries[key] = entry;
    entry.timer?.cancel();
    entry.timer = null;
    entry.borrowers++;
    if (_entries.length > capacity) {
      _entries.remove(_entries.keys.first)!.retire();
    }
    try {
      final ready = entry.client;
      if (ready != null) return ImageConnectionLease._(ready, entry);
      final creating = entry.creating ??= entry.open(settings);
      final client = cancelSignal == null
          ? await creating
          : await Future.any<RhttpClient?>([
              creating,
              cancelSignal.then<RhttpClient?>((_) => null),
            ]);
      if (client == null) {
        entry.release();
        return null;
      }
      return ImageConnectionLease._(client, entry);
    } catch (_) {
      // A retired creation can fail after a replacement has been installed.
      _remove(entry);
      entry.release();
      rethrow;
    }
  }

  void _remove(_Entry entry) {
    if (identical(_entries[entry.key], entry)) _entries.remove(entry.key);
    entry.retire();
  }

  void clear() {
    final entries = _entries.values.toList();
    _entries.clear();
    for (final entry in entries) {
      entry.retire();
    }
  }

  static (_Key, ClientSettings)? _configuration(
    String? source,
    RequestOptions request,
    ClientSettings settings,
    bool upload,
  ) {
    if (source == null ||
        !acceptsSource(source) ||
        request.method.toUpperCase() != 'GET' ||
        request.data != null ||
        upload ||
        !request.persistentConnection ||
        request.headers.keys.any(
          (key) => _excludedHeaders.contains(key.toLowerCase()),
        )) {
      return null;
    }
    final uri = request.uri;
    if ((uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      return null;
    }
    final tls = settings.tlsSettings;
    final dns = settings.dnsSettings;
    if (settings.baseUrl != null ||
        settings.userAgent != null ||
        settings.cookieSettings?.storeCookies == true ||
        settings.throwOnStatusCode ||
        settings.httpVersionPref != HttpVersionPref.all ||
        tls == null ||
        !tls.verifyCertificates ||
        !tls.trustRootCertificates ||
        tls.trustedRootCertificates.isNotEmpty ||
        tls.clientCertificate != null ||
        dns is! StaticDnsSettings ||
        dns.fallback != null) {
      return null;
    }

    String? proxy;
    final configuredProxy = settings.proxySettings;
    if (configuredProxy is StaticProxy &&
        configuredProxy.condition == ProxyCondition.all) {
      final url = configuredProxy.url;
      if (url.contains('@')) return null;
      final parsed = Uri.tryParse(url.contains('://') ? url : 'http://$url');
      if (parsed == null ||
          parsed.host.isEmpty ||
          parsed.userInfo.isNotEmpty ||
          parsed.hasQuery ||
          parsed.hasFragment ||
          (parsed.path.isNotEmpty && parsed.path != '/')) {
        return null;
      }
      proxy = parsed.replace(path: '').toString();
    } else if (configuredProxy is! NoProxy) {
      // A null setting permits native environment proxies.
      return null;
    }
    final policy = settings.redirectSettings;
    int? redirects;
    if (policy is LimitedRedirects) {
      if (policy.maxRedirects < 0 || request.maxRedirects < 0) return null;
      if (request.followRedirects) {
        redirects = request.maxRedirects < policy.maxRedirects
            ? request.maxRedirects
            : policy.maxRedirects;
      }
    } else if (policy is! NoRedirectSetting) {
      return null;
    }

    // Copy the lists too: a settings edit must not mutate an existing client.
    final overrides = SplayTreeMap<String, List<String>>();
    for (final entry in dns.overrides.entries) {
      overrides[entry.key] = List.unmodifiable(entry.value);
    }
    final time = settings.timeoutSettings;
    final key = (
      source: source,
      origin: uri.origin,
      proxy: proxy,
      dns: jsonEncode(overrides),
      sni: tls.sni,
      minTls: tls.minTlsVersion,
      maxTls: tls.maxTlsVersion,
      version: settings.httpVersionPref,
      redirects: policy is LimitedRedirects ? policy.maxRedirects : null,
      followRedirects: request.followRedirects,
      maxRedirects: request.maxRedirects,
      timeout: time?.timeout,
      connect: time?.connectTimeout,
      keepAlive: time?.keepAliveTimeout,
      ping: time?.keepAlivePing,
    );
    return (
      key,
      settings.copyWith(
        dnsSettings: DnsSettings.static(overrides: Map.unmodifiable(overrides)),
        redirectSettings: redirects == null
            ? const RedirectSettings.none()
            : RedirectSettings.limited(redirects),
      ),
    );
  }
}

class _Entry {
  _Entry(this.pool, this.key);

  final ImageConnectionPool pool;
  final _Key key;
  Future<RhttpClient>? creating;
  RhttpClient? client;
  Timer? timer;
  int borrowers = 0;
  bool retired = false;

  Future<RhttpClient> open(ClientSettings settings) async {
    final result = await pool._create(settings);
    creating = null;
    client = result;
    if (retired && borrowers == 0) _dispose();
    return result;
  }

  void release() {
    if (--borrowers != 0) return;
    if (client == null) {
      // The last waiter cancelled. Do not pin a stalled creation in the LRU.
      pool._remove(this);
    } else if (retired) {
      _dispose();
    } else {
      timer = pool._timerZone.createTimer(pool.idle, () => pool._remove(this));
    }
  }

  void retire() {
    retired = true;
    timer?.cancel();
    timer = null;
    if (borrowers == 0) _dispose();
  }

  void _dispose() {
    client?.dispose();
    client = null;
  }
}

class ImageConnectionLease {
  ImageConnectionLease._(this.client, this._entry);

  final RhttpClient client;
  _Entry? _entry;

  void release() {
    final entry = _entry;
    _entry = null;
    entry?.release();
  }
}
