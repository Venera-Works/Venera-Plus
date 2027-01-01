import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/cache_manager.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/network/request_scope.dart';

import 'models.dart';
import 'source.dart';

/// 请求开始时的源实例、注册关系与账号配置。异步返回时对比，避免沿用旧会话。
typedef ComicSourceSession = ({
  ComicSource source,
  ComicSource? registered,
  Object loginToken,
  String identity,
});

class _InfoRefresh {
  final ComicSourceSession context;
  Future<ComicDetails?> cached;
  final requests = <RequestScope?, Future<Res<ComicDetails>>>{};
  int started = 0;
  int latestSuccess = 0;

  _InfoRefresh(this.context, this.cached);
}

final _infoRefreshes = <(ComicSourceSession, String), _InfoRefresh>{};
final _pageRequests = <String, Object>{};
// 旧会话没有账号分区，仅在当前登录期间复用，不读取旧版共享缓存或改写源数据。
final _legacyCachePartitions = Expando<String>();
const _sourceChanged = 'Comic source changed during loading.';

String _readingCacheKey(
  String identity,
  String kind,
  String id, [
  String? chapter,
]) => jsonEncode(['reader-metadata-v1', identity, kind, id, chapter]);

/// Persistent metadata used when resuming a scripted source. Built-in sources
/// retain their own snapshot caches and refresh rules.
extension ComicSourceReadingCache on ComicSource {
  String get _readingCacheIdentity {
    if (filePath.isEmpty) return '';
    final account = data['account'];
    final partition = data[ComicSource.readingCachePartitionKey];
    final identity = jsonEncode([
      key,
      version,
      url,
      account,
      data['settings'],
      if (account == 'ok')
        partition is String && partition.isNotEmpty
            ? partition
            : (_legacyCachePartitions[loginToken] ??= const Uuid().v4()),
    ]);
    return sha256.convert(utf8.encode(identity)).toString();
  }

  ComicSourceSession get readingSession => (
    source: this,
    registered: ComicSource.find(key),
    loginToken: loginToken,
    identity: _readingCacheIdentity,
  );

  Future<T?> _readReadingCache<T>(
    String key,
    T Function(dynamic) decode,
  ) async {
    try {
      final file = await CacheManager().findCache(key);
      if (file != null) return decode(jsonDecode(await file.readAsString()));
    } catch (error, stack) {
      Log.warning('Reader metadata cache', '$error\n$stack');
    }
    return null;
  }

  Future<void> _writeReadingCache(String key, Object value) async {
    try {
      await CacheManager().writeCache(key, utf8.encode(jsonEncode(value)));
    } catch (error, stack) {
      Log.warning('Reader metadata cache', '$error\n$stack');
    }
  }

  /// 追更已在进行时，详情页可复用同一次缓存读取，不触发第二次联网。
  Future<ComicDetails?> readCachedComicInfo(String id) async {
    if (filePath.isEmpty) return null;
    final context = readingSession;
    final cacheKey = _readingCacheKey(context.identity, 'info', id);
    return _readCachedInfo(id, context, cacheKey);
  }

  Future<ComicDetails?> _readCachedInfo(
    String id,
    ComicSourceSession context,
    String cacheKey,
  ) async {
    final active = _infoRefreshes[(context, id)];
    final cached = active != null
        ? await active.cached
        : await _readReadingCache(cacheKey, (value) {
            final json = value as Map<String, dynamic>;
            json['commentCount'] ??= json['commentsCount'];
            return ComicDetails.fromJson(json);
          });
    if (cached == null ||
        cached.sourceKey != key ||
        cached.comicId != id ||
        context != readingSession) {
      return null;
    }
    return cached;
  }

  Future<Res<ComicDetails>> loadComicInfoForReading(
    String id, {
    bool refresh = false,
    void Function(ComicDetails)? onCached,
  }) async {
    if (filePath.isEmpty) return loadComicInfo!(id);
    final context = readingSession;
    final cacheKey = _readingCacheKey(context.identity, 'info', id);
    final key = (context, id);
    final group = _infoRefreshes.putIfAbsent(
      key,
      () => _InfoRefresh(context, _readCachedInfo(id, context, cacheKey)),
    );
    try {
      final cached = group.cached;
      if (!refresh) {
        final previous = await cached;
        if (context != readingSession) return const Res.error(_sourceChanged);
        if (previous != null) return Res(previous);
      }
      // 磁盘读取可以共享，联网只合并同一取消作用域内的请求。
      final scope = RequestScope.current;
      final fresh = group.requests.putIfAbsent(scope, () {
        return _refreshReadingInfo(
          id,
          cacheKey,
          group,
          ++group.started,
        ).whenComplete(() {
          group.requests.remove(scope);
        });
      });
      if (refresh && onCached != null) {
        // 两条路径立即监听，源在磁盘查询完成前抛错时也不会产生未处理异常。
        await Future.wait<void>([
          cached.then((previous) {
            if (previous != null && context == readingSession) {
              onCached(previous);
            }
          }),
          fresh.then<void>((_) {}),
        ]);
      }
      final result = await fresh;
      return context == readingSession
          ? result
          : const Res.error(_sourceChanged);
    } finally {
      if (group.requests.isEmpty && identical(_infoRefreshes[key], group)) {
        _infoRefreshes.remove(key);
      }
    }
  }

  Future<Res<ComicDetails>> _refreshReadingInfo(
    String id,
    String cacheKey,
    _InfoRefresh group,
    int sequence,
  ) async {
    final result = await loadComicInfo!(id);
    final cached = await group.cached;
    if (group.context != readingSession) {
      return const Res.error(_sourceChanged);
    }
    if (sequence < group.latestSuccess ||
        RequestScope.current?.isCancelled == true) {
      return result;
    }
    if (result.success) {
      final comic = result.data;
      // 后发请求失败或取消时，先发请求的成功结果仍需失效旧页地址并更新缓存。
      group.latestSuccess = sequence;
      group.cached = Future.value(comic);
      try {
        if (cached != null) {
          final allPagesChanged =
              cached.updateTime != comic.updateTime ||
              cached.maxPage != comic.maxPage;
          final Iterable<String?> chapters = allPagesChanged
              ? <String?>{
                  null,
                  ...?cached.chapters?.ids,
                  ...?comic.chapters?.ids,
                }
              : comic.chapterPageCounts.keys.where(
                  (chapter) =>
                      cached.chapterPageCounts[chapter] !=
                      comic.chapterPageCounts[chapter],
                );
          final keys = [
            for (final chapter in chapters)
              _readingCacheKey(group.context.identity, 'pages', id, chapter),
          ];
          if (keys.isNotEmpty) {
            // 失效之前启动的图片列表请求不能在失效后重新写入旧地址。
            for (final key in keys) {
              _pageRequests.remove(key);
            }
            await CacheManager().deleteAll(keys);
          }
        }
        if (sequence != group.latestSuccess ||
            group.context != readingSession) {
          return result;
        }
        await _writeReadingCache(cacheKey, {
          ...comic.toJson(),
          'subtitle': comic.subTitle,
          'maxPage': comic.maxPage,
          'stars': comic.stars,
          'thumbnails': null,
        });
      } catch (error, stack) {
        Log.warning('Reader metadata cache', '$error\n$stack');
      }
    }
    return result;
  }

  Future<Res<List<String>>> loadComicPagesForReading(
    String id,
    String? chapter, {
    bool refresh = false,
  }) async {
    if (filePath.isEmpty) return loadComicPages!(id, chapter);
    final context = readingSession;
    final cacheKey = _readingCacheKey(context.identity, 'pages', id, chapter);
    if (!refresh) {
      final cached = await _readReadingCache(
        cacheKey,
        (value) => List<String>.from(value),
      );
      if (context != readingSession) return const Res.error(_sourceChanged);
      if (cached?.isNotEmpty == true) return Res(cached!);
    }
    final request = Object();
    _pageRequests[cacheKey] = request;
    try {
      final result = await loadComicPages!(id, chapter);
      if (context != readingSession) return const Res.error(_sourceChanged);
      if (identical(_pageRequests[cacheKey], request) &&
          result.success &&
          result.data.isNotEmpty) {
        await _writeReadingCache(cacheKey, result.data);
      }
      return context == readingSession
          ? result
          : const Res.error(_sourceChanged);
    } finally {
      if (identical(_pageRequests[cacheKey], request)) {
        _pageRequests.remove(cacheKey);
      }
    }
  }
}
