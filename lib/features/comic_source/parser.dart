import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/file_system.dart';
import 'package:venera_plus/foundation/js_engine.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'category.dart';
import 'comic_type_bridge.dart';
import 'favorites.dart';
import 'js_bridge.dart';
import 'models.dart';
import 'normalization.dart';
import 'source.dart';
import 'source_files.dart';
import 'types.dart';

/// return true if ver1 > ver2
bool compareSemVer(String ver1, String ver2) {
  ver1 = ver1.replaceFirst("-", ".");
  ver2 = ver2.replaceFirst("-", ".");
  List<String> v1 = ver1.split('.');
  List<String> v2 = ver2.split('.');

  for (int i = 0; i < 3; i++) {
    int num1 = int.parse(v1[i]);
    int num2 = int.parse(v2[i]);

    if (num1 > num2) {
      return true;
    } else if (num1 < num2) {
      return false;
    }
  }

  var v14 = v1.elementAtOrNull(3);
  var v24 = v2.elementAtOrNull(3);

  if (v14 != v24) {
    if (v14 == null && v24 != "hotfix") {
      return true;
    } else if (v14 == null) {
      return false;
    }
    if (v24 == null) {
      if (v14 == "hotfix") {
        return true;
      }
      return false;
    }
    return v14.compareTo(v24) > 0;
  }

  return false;
}

class ComicSourceParseException implements Exception {
  final String message;

  ComicSourceParseException(this.message);

  @override
  String toString() {
    return message;
  }
}

String sourceClassName(String script) {
  final match = RegExp(
    r'^\s*class\s+([a-zA-Z_$][a-zA-Z0-9_$]*)\s+extends\s+ComicSource\b',
    multiLine: true,
  ).firstMatch(script.replaceFirst('\uFEFF', ''));
  if (match == null) {
    throw ComicSourceParseException(
      'Expected a class declaration extending ComicSource.',
    );
  }
  return match.group(1)!;
}

class SourceAlreadyInstalledException extends ComicSourceParseException {
  SourceAlreadyInstalledException(this.key) : super('key($key) already exists');
  final String key;
}

enum ComicSourceKeyProbeFailure {
  emptyScript,
  missingEntryClass,
  syntaxError,
  unsupportedHostApi,
  timeout,
  memoryLimit,
  invalidKey,
  evaluationError,
  runtimeFailure,
}

class ComicSourceKeyProbeResult {
  final String? key;
  final ComicSourceKeyProbeFailure? failure;
  final String? blockedMethod;
  final int? line;
  final String? reason;

  const ComicSourceKeyProbeResult.success(this.key)
    : failure = null,
      blockedMethod = null,
      line = null,
      reason = null;

  const ComicSourceKeyProbeResult.failure(
    this.failure, {
    this.blockedMethod,
    this.line,
    this.reason,
  }) : key = null;

  bool get isSuccess => key != null && failure == null;

  @override
  String toString() => isSuccess
      ? 'ComicSourceKeyProbeResult.success($key)'
      : 'ComicSourceKeyProbeResult.failure($failure, blockedMethod: $blockedMethod, line: $line, reason: $reason)';
}

class ComicSourceParser {
  /// Reads metadata in a separate QuickJS runtime with local random/UUID
  /// helpers only.
  /// Candidate constructors and getters cannot access live HTTP, cookies,
  /// installed sources, UI, or source sessions, even before conflict selection.
  static Future<ComicSourceKeyProbeResult> probeKey(
    String js, [
    String? filePath,
  ]) => _probe(js, filePath, validateMetadata: false);

  static Future<ComicSourceKeyProbeResult> probeScript(
    String js,
    String filePath,
  ) => _probe(js, filePath, validateMetadata: true);

  static Future<ComicSourceKeyProbeResult> _probe(
    String js,
    String? filePath, {
    required bool validateMetadata,
  }) async {
    final trimmed = js.replaceFirst('\uFEFF', '').trim();
    if (trimmed.isEmpty) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.emptyScript,
        reason: 'Empty script',
      );
    }

    String className;
    try {
      className = sourceClassName(js);
    } catch (_) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.missingEntryClass,
        reason: 'Missing entry class extending ComicSource',
      );
    }

    FlutterQjs? runtime;
    var candidatePhaseStarted = false;
    try {
      final definitions = await JsEngine.loadApiDefinitions();
      final random = math.Random();
      runtime = FlutterQjs(timeout: 1000, memoryLimit: 32 * 1024 * 1024);
      unawaited(runtime.dispatch());

      final setGlobalFunc =
          runtime.evaluate('(key, value) => { this[key] = value; }')
              as JSInvokable;
      try {
        setGlobalFunc([
          'sendMessage',
          (dynamic message) {
            if (message is Map && message['method'] == 'random') {
              final num min = (message['min'] ?? 0) as num;
              final num max = (message['max'] ?? 1) as num;
              final String type = message['type'] as String;
              final value = min + (max - min) * random.nextDouble();
              return type == 'double' ? value : value.toInt();
            }
            if (message is Map && message['method'] == 'uuid') {
              return const Uuid().v1();
            }
            throw 'UnsupportedHostApiException';
          },
        ]);
        setGlobalFunc(['appVersion', App.version]);
      } finally {
        setGlobalFunc.free();
      }

      JSRef.freeRecursive(
        runtime.evaluate('$definitions\n;void 0;', name: '<metadata-api>'),
      );

      candidatePhaseStarted = true;
      final dynamic result = runtime.evaluate('''(() => {
        ${js.replaceFirst('\uFEFF', '').replaceAll('\r\n', '\n')}
        const instance = new $className();
        if ($validateMetadata) {
          for (const field of ['name', 'version']) {
            const value = instance[field];
            if (typeof value !== 'string' || !value.trim()) {
              throw new TypeError(field + ' is required');
            }
          }
          return [instance.key, instance.minAppVersion];
        }
        return instance.key;
      })()''', name: filePath ?? '<metadata>');
      try {
        final dynamic key = validateMetadata ? result[0] : result;
        if (validateMetadata) _checkMinimumVersion(result[1]);
        if (key is String && SourceFileMetadata.isValidKey(key)) {
          return ComicSourceKeyProbeResult.success(key);
        }
        return const ComicSourceKeyProbeResult.failure(
          ComicSourceKeyProbeFailure.invalidKey,
          reason: 'Key is invalid or not a stable identifier',
        );
      } finally {
        JSRef.freeRecursive(result);
      }
    } catch (e) {
      if (!candidatePhaseStarted) {
        return const ComicSourceKeyProbeResult.failure(
          ComicSourceKeyProbeFailure.runtimeFailure,
          reason: 'Runtime failure during environment initialization',
        );
      }
      return _classifyProbeError(e);
    } finally {
      try {
        runtime?.close();
      } finally {
        runtime?.port.close();
      }
    }
  }

  static ComicSourceKeyProbeResult _classifyProbeError(Object e) {
    if (e is TimeoutException) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.timeout,
        reason: 'Timeout during probing',
      );
    }

    final errStr = e.toString();
    final lower = errStr.toLowerCase();

    if (lower.contains('unsupportedhostapiexception')) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.unsupportedHostApi,
        reason: 'Unsupported host API invoked during metadata probing',
      );
    }

    if (lower.contains('interrupted') || lower.contains('timeout')) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.timeout,
        reason: 'Execution timed out',
      );
    }

    if (lower.contains('out of memory') || lower.contains('stack overflow')) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.memoryLimit,
        reason: 'Memory limit exceeded',
      );
    }

    if (lower.contains('syntaxerror')) {
      int? line;
      final lineMatch = RegExp(r':(\d+)(?::\d+)?').firstMatch(errStr);
      if (lineMatch != null) {
        line = int.tryParse(lineMatch.group(1)!);
      }
      return ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.syntaxError,
        line: line,
        reason: 'Syntax error',
      );
    }

    if (e is JSError ||
        lower.contains('referenceerror') ||
        lower.contains('typeerror') ||
        lower.contains('rangeerror')) {
      return const ComicSourceKeyProbeResult.failure(
        ComicSourceKeyProbeFailure.evaluationError,
        reason: 'Evaluation error in candidate constructor or key getter',
      );
    }

    return const ComicSourceKeyProbeResult.failure(
      ComicSourceKeyProbeFailure.runtimeFailure,
      reason: 'Runtime failure during probing',
    );
  }

  String? _rollbackToken;

  /// Restore the previous runtime object if a later disk commit fails.
  void rollback() {
    final token = _rollbackToken;
    if (token == null) return;
    try {
      JsEngine().runCode('''(() => {
        const slot = ComicSource._rollbackSlots?.[${jsonEncode(token)}];
        if (slot == null) return;
        if (slot.hasPrevious) ComicSource.sources[slot.key] = slot.previous;
        else delete ComicSource.sources[slot.key];
      })()''');
    } finally {
      commit();
    }
  }

  void commit() {
    final token = _rollbackToken;
    if (token == null) return;
    try {
      JsEngine().runCode(
        'delete ComicSource._rollbackSlots?.[${jsonEncode(token)}];',
      );
    } finally {
      _rollbackToken = null;
    }
  }

  /// comic source key
  String? _key;

  String? _name;

  /// Parses a source script and registers it with the active runtime.
  /// Set [deferMetadata] when the caller owns the final metadata commit.
  Future<ComicSource> createAndParse(
    String js,
    String fileName, {
    String? expectedKey,
    bool retainRollback = false,
    bool deferMetadata = false,
  }) async {
    final probe = await ComicSourceParser.probeKey(js);
    if (!probe.isSuccess || probe.key == null) {
      throw ComicSourceParseException(
        'Failed to probe comic source key: ${probe.failure?.name ?? "unknown"}',
      );
    }
    final key = probe.key!;
    if (expectedKey != null && key != expectedKey) {
      throw ComicSourceParseException(
        'Source key mismatch: expected $expectedKey, got $key',
      );
    }

    if (!fileName.endsWith('.js')) {
      fileName = '$fileName.js';
    }
    fileName = p.basename(fileName);
    SourceFileMetadata.validateFileName(fileName);

    final sourceDir = Directory(FilePath.join(App.dataPath, 'comic_source'));
    await sourceDir.create(recursive: true);

    var file = File(FilePath.join(sourceDir.path, fileName));
    if (await file.exists()) {
      int i = 0;
      while (await file.exists()) {
        final baseName = fileName.substring(0, fileName.length - 3);
        file = File(FilePath.join(sourceDir.path, '$baseName($i).js'));
        i++;
      }
    }

    final targetFilename = p.basename(file.path);
    final stageFile = File(
      FilePath.join(sourceDir.path, '$targetFilename.stage'),
    );
    final expectedDigest = SourceFileMetadata.digest(js);
    try {
      await stageFile.writeAsString(js, flush: true);
      final stagedContent = await stageFile.readAsString();
      if (stagedContent != js) {
        throw const FileSystemException(
          'Staged source content verification failed',
        );
      }
      await SourceFileMetadata.atomicReplace(
        stageFile,
        file,
        beforeCommit: () {
          final stagedDigest = stageFile.existsSync()
              ? SourceFileMetadata.digest(stageFile.readAsStringSync())
              : null;
          if (file.existsSync() || stagedDigest != expectedDigest) {
            throw const FileSystemException(
              'Staged source changed or target appeared before commit',
            );
          }
        },
      );
    } catch (_) {
      await stageFile.deleteIfExists();
      rethrow;
    }

    try {
      final source = await parse(
        js,
        file.path,
        expectedKey: expectedKey ?? key,
        retainRollback: retainRollback,
      );
      if (!deferMetadata) {
        await SourceFileMetadata.recordValidated(
          sourceDir,
          key: source.key,
          filename: targetFilename,
          content: js,
          originFilename: fileName,
        );
      }
      return source;
    } catch (e) {
      await file.deleteIfExists();
      rethrow;
    }
  }

  Future<ComicSource> parse(
    String js,
    String filePath, {
    String? expectedKey,
    bool replacing = false,
    bool retainRollback = false,
    Map<String, dynamic>? currentData,
  }) async {
    try {
      final settings = <String, Map<String, dynamic>>{};
      if (expectedKey != null) SourceFileMetadata.validateKey(expectedKey);
      final data = expectedKey == null
          ? null
          : currentData == null
          ? await ComicSource.readData(expectedKey)
          : Map<String, dynamic>.from(jsonDecode(jsonEncode(currentData)));
      final initialSnapshot = jsonEncode(data);
      ComicSource parseScript() => _parse(
        js,
        filePath,
        expectedKey: expectedKey,
        replacing: replacing,
        settings: settings,
        initialData: data,
      );
      final source = expectedKey == null || data == null
          ? parseScript()
          : withParsingSession(expectedKey, data, settings, parseScript);
      if (data == null) {
        await source.loadData();
      } else if (jsonEncode(data) != initialSnapshot) {
        if (retainRollback) source.stageDataWrites();
        await source.saveData();
      }
      if (!retainRollback) commit();
      return source;
    } catch (_) {
      rollback();
      rethrow;
    } finally {
      JsEngine().runCode("delete this['temp'];");
    }
  }

  static void _checkMinimumVersion(String? minAppVersion) {
    if (minAppVersion != null &&
        compareSemVer(minAppVersion, App.version.split('-').first)) {
      throw ComicSourceParseException(
        "minAppVersion @version is required".tlParams({
          "version": minAppVersion,
        }),
      );
    }
  }

  ComicSource _parse(
    String js,
    String filePath, {
    String? expectedKey,
    bool replacing = false,
    required Map<String, Map<String, dynamic>> settings,
    required Map<String, dynamic>? initialData,
  }) {
    configureComicTypeSourceKeyResolver();
    if (initialData == null) configureComicSourceJsDataBridge();
    final digest = SourceFileMetadata.digest(js);
    js = js.replaceAll("\r\n", "\n");
    final className = sourceClassName(js);
    JsEngine().runCode("""(() => { $js
        this['temp'] = new $className()
      }).call()
    """, filePath);
    _name =
        JsEngine().runCode("this['temp'].name") ??
        (throw ComicSourceParseException('name is required'));
    var key =
        JsEngine().runCode("this['temp'].key") ??
        (throw ComicSourceParseException('key is required'));
    var version =
        JsEngine().runCode("this['temp'].version") ??
        (throw ComicSourceParseException('version is required'));
    var minAppVersion = JsEngine().runCode("this['temp'].minAppVersion");
    var url = JsEngine().runCode("this['temp'].url");
    if (expectedKey != null && key != expectedKey) {
      throw ComicSourceParseException(
        'The downloaded script does not match this source.'.tl,
      );
    }
    _checkMinimumVersion(minAppVersion);
    for (var source in ComicSource.all()) {
      if (source.key == key && !(replacing && expectedKey == key)) {
        throw SourceAlreadyInstalledException(key);
      }
    }
    _key = key;
    _checkKeyValidation();

    final token = const Uuid().v4();
    _rollbackToken = token;
    JsEngine().runCode('''(() => {
      const key = ${jsonEncode(key)};
      const slots = ComicSource._rollbackSlots ??= Object.create(null);
      slots[${jsonEncode(token)}] = {
        key,
        hasPrevious: Object.prototype.hasOwnProperty.call(ComicSource.sources, key),
        previous: ComicSource.sources[key],
      };
      ComicSource.sources[key] = this['temp'];
    })()''');

    settings.addAll(_parseSettings());
    return ComicSource(
      _name!,
      key,
      _loadAccountConfig(),
      _loadCategoryData(),
      _loadCategoryComicsData(),
      _loadFavoriteData(),
      _loadExploreData(),
      _loadSearchData(),
      settings,
      _parseLoadComicFunc(),
      _parseThumbnailLoader(),
      _parseLoadComicPagesFunc(),
      _parseImageLoadingConfigFunc(),
      _parseThumbnailLoadingConfigFunc(),
      filePath,
      url ?? "",
      version ?? "1.0.0",
      _parseCommentsLoader(),
      _parseSendCommentFunc(),
      _parseChapterCommentsLoader(),
      _parseSendChapterCommentFunc(),
      _parseLikeFunc(),
      _parseVoteCommentFunc(),
      _parseLikeCommentFunc(),
      _parseIdMatch(),
      _parseTranslation(),
      _parseClickTagEvent(),
      _parseTagSuggestionSelectFunc(),
      _parseLinkHandler(),
      _getValue("search.enableTagsSuggestions") ?? false,
      _getValue("comic.enableTagsTranslate") ?? false,
      _parseStarRatingFunc(),
      _parseArchiveDownloader(),
      updateReadProgressFunc: _parseUpdateReadProgressFunc(),
      replyCommentFunc: _parseReplyCommentFunc(),
      loadRecommendations: _parseLoadRecommendationsFunc(),
      scriptDigest: digest,
      initialData: initialData,
    );
  }

  void _checkKeyValidation() {
    // 仅允许数字和字母以及下划线
    if (!_key!.contains(RegExp(r"^[a-zA-Z_][a-zA-Z0-9_]*$"))) {
      throw ComicSourceParseException("key $_key is invalid");
    }
  }

  bool _checkExists(String index) {
    return JsEngine().runCode('${_propertyPath(index)} != null');
  }

  dynamic _getValue(String index) {
    return JsEngine().runCode(_propertyPath(index));
  }

  // Optional sections such as search/account may be absent altogether.
  String _propertyPath(String index) =>
      'ComicSource.sources.$_key?.${index.replaceAll(RegExp(r'(?<!\?)\.'), '?.')}';

  Res<List<Comic>> _parseComicListResult(dynamic value, String subDataKey) {
    final data = normalizeComicSourceStringKeyedMap(value);
    final comics = normalizeComicSourceComicList(data?["comics"], _key!);
    if (data == null || comics == null) {
      throw "Invalid data";
    }
    return Res(comics, subData: data[subDataKey]);
  }

  AccountConfig? _loadAccountConfig() {
    if (!_checkExists("account")) {
      return null;
    }

    Future<Res<bool>> Function(String account, String pwd)? login;

    if (_checkExists("account.login")) {
      login = (account, pwd) async {
        try {
          await JsEngine().runCode("""
          ComicSource.sources.$_key.account.login(${jsonEncode(account)},
          ${jsonEncode(pwd)})
        """);
          var source = ComicSource.find(_key!)!;
          source.setAccount(<String>[account, pwd]);
          source.saveData();
          return const Res(true);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      };
    }

    void logout() {
      JsEngine().runCode("ComicSource.sources.$_key.account.logout()");
    }

    bool Function(String url, String title)? checkLoginStatus;

    void Function()? onLoginSuccess;

    if (_checkExists('account.loginWithWebview')) {
      checkLoginStatus = (url, title) {
        return JsEngine().runCode("""
            ComicSource.sources.$_key.account.loginWithWebview.checkStatus(
              ${jsonEncode(url)}, ${jsonEncode(title)})
          """);
      };

      if (_checkExists('account.loginWithWebview.onLoginSuccess')) {
        onLoginSuccess = () {
          JsEngine().runCode("""
            ComicSource.sources.$_key.account.loginWithWebview.onLoginSuccess()
          """);
        };
      }
    }

    Future<bool> Function(List<String>)? validateCookies;

    if (_checkExists('account.loginWithCookies?.validate')) {
      validateCookies = (cookies) async {
        try {
          var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.account.loginWithCookies.validate(${jsonEncode(cookies)})
          """);
          return res;
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return false;
        }
      };
    }

    return AccountConfig(
      login,
      _getValue("account.loginWithWebview?.url"),
      _getValue("account.registerWebsite"),
      logout,
      checkLoginStatus,
      onLoginSuccess,
      ListOrNull.from(_getValue("account.loginWithCookies?.fields")),
      validateCookies,
    );
  }

  List<ExplorePageData> _loadExploreData() {
    if (!_checkExists("explore")) {
      return const [];
    }
    var length = JsEngine().runCode("ComicSource.sources.$_key.explore.length");
    var pages = <ExplorePageData>[];
    for (int i = 0; i < length; i++) {
      final String title = _getValue("explore[$i].title");
      final String type = _getValue("explore[$i].type");
      Future<Res<List<ExplorePagePart>>> Function()? loadMultiPart;
      Future<Res<List<Comic>>> Function(int page)? loadPage;
      Future<Res<List<Comic>>> Function(String? next)? loadNext;
      Future<Res<List<Object>>> Function(int index)? loadMixed;
      if (type == "singlePageWithMultiPart") {
        loadMultiPart = () async {
          try {
            var res = await JsEngine().runReadCode(
              "ComicSource.sources.$_key.explore[$i].load()",
            );
            return Res(
              List.from(
                res.keys
                    .map(
                      (e) => ExplorePagePart(
                        e,
                        (res[e] as List)
                            .map<Comic>((e) => Comic.fromJson(e, _key!))
                            .toList(),
                        null,
                      ),
                    )
                    .toList(),
              ),
            );
          } catch (e, s) {
            Log.error("Data Analysis", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      } else if (type == "multiPageComicList") {
        if (_checkExists("explore[$i].load")) {
          loadPage = (int page) async {
            try {
              var res = await JsEngine().runReadCode(
                "ComicSource.sources.$_key.explore[$i].load(${jsonEncode(page)})",
              );
              return Res(
                List.generate(
                  res["comics"].length,
                  (index) => Comic.fromJson(res["comics"][index], _key!),
                ),
                subData: res["maxPage"],
              );
            } catch (e, s) {
              Log.error("Network", "$e\n$s");
              return Res.error(e.toString());
            }
          };
        } else {
          loadNext = (next) async {
            try {
              var res = await JsEngine().runReadCode(
                "ComicSource.sources.$_key.explore[$i].loadNext(${jsonEncode(next)})",
              );
              return Res(
                List.generate(
                  res["comics"].length,
                  (index) => Comic.fromJson(res["comics"][index], _key!),
                ),
                subData: res["next"],
              );
            } catch (e, s) {
              Log.error("Network", "$e\n$s");
              return Res.error(e.toString());
            }
          };
        }
      } else if (type == "multiPartPage") {
        loadMultiPart = () async {
          try {
            var res = await JsEngine().runReadCode(
              "ComicSource.sources.$_key.explore[$i].load()",
            );
            return Res(
              List.from(
                (res as List).map((e) {
                  return ExplorePagePart(
                    e['title'],
                    (e['comics'] as List).map((e) {
                      return Comic.fromJson(e, _key!);
                    }).toList(),
                    PageJumpTarget.parse(_key!, e['viewMore']),
                  );
                }),
              ),
            );
          } catch (e, s) {
            Log.error("Data Analysis", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      } else if (type == 'mixed') {
        loadMixed = (index) async {
          try {
            var res = await JsEngine().runReadCode(
              "ComicSource.sources.$_key.explore[$i].load(${jsonEncode(index)})",
            );
            var list = <Object>[];
            for (var data in (res['data'] as List)) {
              if (data is List) {
                list.add(data.map((e) => Comic.fromJson(e, _key!)).toList());
              } else if (data is Map) {
                list.add(
                  ExplorePagePart(
                    data['title'],
                    (data['comics'] as List).map((e) {
                      return Comic.fromJson(e, _key!);
                    }).toList(),
                    data['viewMore'],
                  ),
                );
              }
            }
            return Res(list, subData: res['maxPage']);
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      }
      pages.add(
        ExplorePageData(
          title,
          switch (type) {
            "singlePageWithMultiPart" =>
              ExplorePageType.singlePageWithMultiPart,
            "multiPartPage" => ExplorePageType.singlePageWithMultiPart,
            "multiPageComicList" => ExplorePageType.multiPageComicList,
            "mixed" => ExplorePageType.mixed,
            _ => throw ComicSourceParseException(
              "Unknown explore page type $type",
            ),
          },
          loadPage,
          loadNext,
          loadMultiPart,
          loadMixed,
        ),
      );
    }
    return pages;
  }

  CategoryData? _loadCategoryData() {
    final sourceKey = _key!;
    final doc = JsEngine().runCode('''(() => {
      const category = ComicSource.sources[${jsonEncode(sourceKey)}]?.category;
      const title = category?.title;
      if (title == null) return null;
      return JSON.stringify({
        title,
        enableRankingPage: category.enableRankingPage,
        parts: category.parts.map(part => {
          if (part == null || typeof part !== 'object') return null;
          const categories = part.categories;
          if (categories != null && !Array.isArray(categories)) return null;
          return {
            name: part.name,
            type: part.type,
            categories,
            randomNumber: part.randomNumber,
            itemType: part.itemType,
            categoryParams: part.categoryParams,
            groupParam: part.groupParam,
            hasLoader: typeof part.loader === 'function',
          };
        }),
      }, (_, value) => value ?? null);
    })()''');
    final Map<String, dynamic> category;
    try {
      if (doc == null) return null;
      category = jsonDecode(doc as String) as Map<String, dynamic>;
    } finally {
      JSRef.freeRecursive(doc);
    }

    final String title = category["title"];
    final bool? enableRankingPage = category["enableRankingPage"];
    final parts = category["parts"] as List;
    final categoryParts = <BaseCategoryPart>[];

    for (var partIndex = 0; partIndex < parts.length; partIndex++) {
      final c = parts[partIndex];
      if (c is! Map) continue;
      final List? categories = c["categories"];
      final String name = c["name"];
      final String type = c["type"];
      if (categories == null || categories.isEmpty || categories.first is Map) {
        // 新格式
        final cs = categories
            ?.map(
              (e) => CategoryItem(
                e['label'],
                PageJumpTarget.parse(sourceKey, e['target']),
              ),
            )
            .toList();
        if (type != "dynamic" && (cs == null || cs.isEmpty)) {
          continue;
        }
        if (type == "fixed") {
          categoryParts.add(FixedCategoryPart(name, cs!));
        } else if (type == "random") {
          categoryParts.add(
            RandomCategoryPart(name, cs!, c["randomNumber"] ?? 1),
          );
        } else if (type == "dynamic" && categories == null) {
          if (c["hasLoader"] != true) {
            throw "DynamicCategoryPart loader must be a function";
          }
          categoryParts.add(
            DynamicCategoryPart(
              name,
              (_) => _invokeDynamicCategoryLoader(sourceKey, partIndex),
              sourceKey,
            ),
          );
        }
      } else {
        // 旧格式
        final List<String> tags = List.from(categories);
        final String itemType = c["itemType"];
        List<String>? categoryParams = ListOrNull.from(c["categoryParams"]);
        final String? groupParam = c["groupParam"];
        if (groupParam != null) {
          categoryParams = List.filled(tags.length, groupParam);
        }
        var cs = <CategoryItem>[];
        for (int i = 0; i < tags.length; i++) {
          PageJumpTarget target;
          if (itemType == 'category') {
            target = PageJumpTarget(sourceKey, 'category', {
              "category": tags[i],
              "param": categoryParams?.elementAtOrNull(i),
            });
          } else if (itemType == 'search') {
            target = PageJumpTarget(sourceKey, 'search', {"keyword": tags[i]});
          } else if (itemType == 'search_with_namespace') {
            target = PageJumpTarget(sourceKey, 'search', {
              "keyword": "$name:$tags[i]",
            });
          } else {
            target = PageJumpTarget(sourceKey, itemType, null);
          }
          cs.add(CategoryItem(tags[i], target));
        }
        if (type == "fixed") {
          categoryParts.add(FixedCategoryPart(name, cs));
        } else if (type == "random") {
          categoryParts.add(
            RandomCategoryPart(name, cs, c["randomNumber"] ?? 1),
          );
        }
      }
    }

    return CategoryData(
      title: title,
      categories: categoryParts,
      enableRankingPage: enableRankingPage ?? false,
      key: title,
    );
  }

  static dynamic _invokeDynamicCategoryLoader(String sourceKey, int partIndex) {
    return JsEngine().runCode('''(() => {
      const part = ComicSource.sources[${jsonEncode(sourceKey)}]?.category?.parts?.[$partIndex];
      const loader = part?.loader;
      if (typeof loader !== 'function') {
        throw new TypeError('DynamicCategoryPart loader must be a function');
      }
      return loader.call(part);
    })()''');
  }

  CategoryComicsData? _loadCategoryComicsData() {
    if (!_checkExists("categoryComics")) return null;

    List<CategoryComicsOptions>? options;
    if (_checkExists("categoryComics.optionList")) {
      options = <CategoryComicsOptions>[];
      for (var element in _getValue("categoryComics.optionList") ?? []) {
        LinkedHashMap<String, String> map = LinkedHashMap<String, String>();
        for (var option in element["options"]) {
          if (option.isEmpty || !option.contains("-")) {
            continue;
          }
          var split = option.split("-");
          var key = split.removeAt(0);
          var value = split.join("-");
          map[key] = value;
        }
        options.add(
          CategoryComicsOptions(
            element["label"] ?? "",
            map,
            List.from(element["notShowWhen"] ?? []),
            element["showWhen"] == null ? null : List.from(element["showWhen"]),
          ),
        );
      }
    }

    CategoryOptionsLoader? optionLoader;
    if (_checkExists("categoryComics.optionLoader")) {
      optionLoader = (category, param) async {
        try {
          dynamic res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.categoryComics.optionLoader(
            ${jsonEncode(category)}, ${jsonEncode(param)})
        """);
          if (res is! List) {
            return Res.error(
              "Invalid data:\nExpected: List\nGot: ${res.runtimeType}",
            );
          }
          var options = <CategoryComicsOptions>[];
          for (var element in res) {
            if (element is! Map) {
              return Res.error(
                "Invalid option data:\nExpected: Map\nGot: ${element.runtimeType}",
              );
            }
            LinkedHashMap<String, String> map = LinkedHashMap<String, String>();
            for (var option in element["options"] ?? []) {
              if (option.isEmpty || !option.contains("-")) {
                continue;
              }
              var split = option.split("-");
              var key = split.removeAt(0);
              var value = split.join("-");
              map[key] = value;
            }
            options.add(
              CategoryComicsOptions(
                element["label"] ?? "",
                map,
                List.from(element["notShowWhen"] ?? []),
                element["showWhen"] == null
                    ? null
                    : List.from(element["showWhen"]),
              ),
            );
          }
          return Res(options);
        } catch (e) {
          Log.error("Data Analysis", "Failed to load category options.\n$e");
          return Res.error(e.toString());
        }
      };
    }

    RankingData? rankingData;
    if (_checkExists("categoryComics.ranking")) {
      var options = <String, String>{};
      for (var option in _getValue("categoryComics.ranking.options")) {
        if (option.isEmpty || !option.contains("-")) {
          continue;
        }
        var split = option.split("-");
        var key = split.removeAt(0);
        var value = split.join("-");
        options[key] = value;
      }
      Future<Res<List<Comic>>> Function(String option, int page)? load;
      Future<Res<List<Comic>>> Function(String option, String? next)?
      loadWithNext;
      if (_checkExists("categoryComics.ranking.load")) {
        load = (option, page) async {
          try {
            var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.categoryComics.ranking.load(
              ${jsonEncode(option)}, ${jsonEncode(page)})
          """);
            return _parseComicListResult(res, "maxPage");
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      } else {
        loadWithNext = (option, next) async {
          try {
            var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.categoryComics.ranking.loadWithNext(
              ${jsonEncode(option)}, ${jsonEncode(next)})
          """);
            return _parseComicListResult(res, "next");
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      }
      rankingData = RankingData(options, load, loadWithNext);
    }

    if (options == null && optionLoader == null) {
      options = [];
    }

    return CategoryComicsData(
      options: options,
      optionsLoader: optionLoader,
      load: (category, param, options, page) async {
        try {
          var res = await JsEngine().runReadCode("""
              ComicSource.sources.$_key.categoryComics.load(
                ${jsonEncode(category)},
                ${jsonEncode(param)},
                ${jsonEncode(options)},
                ${jsonEncode(page)}
              )
            """);
          return _parseComicListResult(res, "maxPage");
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      },
      rankingData: rankingData,
    );
  }

  SearchPageData? _loadSearchData() {
    if (!_checkExists("search")) return null;
    var options = <SearchOptions>[];
    for (var element in _getValue("search.optionList") ?? []) {
      LinkedHashMap<String, String> map = LinkedHashMap<String, String>();
      for (var option in element["options"]) {
        if (option.isEmpty || !option.contains("-")) {
          continue;
        }
        var split = option.split("-");
        var key = split.removeAt(0);
        var value = split.join("-");
        map[key] = value;
      }
      options.add(
        SearchOptions(
          map,
          element["label"],
          element['type'] ?? 'select',
          element['default'] == null ? null : jsonEncode(element['default']),
        ),
      );
    }

    SearchFunction? loadPage;

    SearchNextFunction? loadNext;

    if (_checkExists('search.load')) {
      loadPage = (keyword, page, searchOption) async {
        try {
          var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.search.load(
            ${jsonEncode(keyword)}, ${jsonEncode(searchOption)}, ${jsonEncode(page)})
        """);
          return _parseComicListResult(res, "maxPage");
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      };
    } else {
      loadNext = (keyword, next, searchOption) async {
        try {
          var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.search.loadNext(
            ${jsonEncode(keyword)}, ${jsonEncode(searchOption)}, ${jsonEncode(next)})
        """);
          return _parseComicListResult(res, "next");
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      };
    }

    return SearchPageData(options, loadPage, loadNext);
  }

  LoadComicFunc? _parseLoadComicFunc() {
    return (id) async {
      try {
        var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadInfo(${jsonEncode(id)})
        """);
        res = normalizeComicSourceComicDetails(res, _key!, id);
        if (res == null) throw "Invalid data";
        return Res(ComicDetails.fromJson(res));
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  LoadRecommendationsFunc? _parseLoadRecommendationsFunc() {
    final path = _propertyPath('comic.loadRecommendations');
    if (JsEngine().runCode("typeof $path") != 'function') return null;
    return (id) async {
      try {
        final result = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadRecommendations(${jsonEncode(id)})
        """);
        final comics = normalizeComicSourceComicList(result, _key!);
        if (comics == null) throw "Invalid data";
        return Res(comics);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  LoadComicPagesFunc? _parseLoadComicPagesFunc() {
    return (id, ep) async {
      try {
        var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadEp(${jsonEncode(id)}, ${jsonEncode(ep)})
        """);
        final result = normalizeComicSourceStringListResult(res, "images");
        if (result == null) throw "Invalid data";
        return Res(result.items);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  UpdateReadProgressFunc? _parseUpdateReadProgressFunc() {
    if (!_checkExists("comic.updateReadProgress")) return null;
    return (comicId, epId, page) async {
      try {
        await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.updateReadProgress(
            ${jsonEncode(comicId)}, ${jsonEncode(epId)}, ${jsonEncode(page)})
        """);
        return const Res(true);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  FavoriteData? _loadFavoriteData() {
    if (!_checkExists("favorites")) return null;

    final bool multiFolder = _getValue("favorites.multiFolder");
    final bool? isOldToNewSort = _getValue("favorites.isOldToNewSort");
    final bool? singleFolderForSingleComic = _getValue(
      "favorites.singleFolderForSingleComic",
    );

    Future<Res<T>> retryZone<T>(Future<Res<T>> Function() func) async {
      if (!ComicSource.find(_key!)!.isLogged) {
        return const Res.error("Not login");
      }
      var res = await func();
      if (res.error && res.errorMessage!.contains("Login expired")) {
        var reLoginRes = await ComicSource.find(_key!)!.reLogin();
        if (!reLoginRes) {
          return const Res.error("Login expired and re-login failed");
        } else {
          return func();
        }
      }
      return res;
    }

    Future<Res<bool>> addOrDelFavFunc(
      String comicId,
      String folderId,
      bool isAdding,
      String? favId,
    ) async {
      func() async {
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.addOrDelFavorite(
              ${jsonEncode(comicId)}, ${jsonEncode(folderId)}, ${jsonEncode(isAdding)})
          """);
          return const Res(true);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res<bool>.error(e.toString());
        }
      }

      return retryZone(func);
    }

    Future<Res<List<Comic>>> Function(int page, [String? folder])? loadComic;

    Future<Res<List<Comic>>> Function(String? next, [String? folder])? loadNext;

    if (_checkExists("favorites.loadComics")) {
      loadComic = (int page, [String? folder]) async {
        Future<Res<List<Comic>>> func() async {
          try {
            var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.favorites.loadComics(
              ${jsonEncode(page)}, ${jsonEncode(folder)})
          """);
            return _parseComicListResult(res, "maxPage");
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        }

        return retryZone(func);
      };
    }

    if (_checkExists("favorites.loadNext")) {
      loadNext = (String? next, [String? folder]) async {
        Future<Res<List<Comic>>> func() async {
          try {
            var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.favorites.loadNext(
              ${jsonEncode(next)}, ${jsonEncode(folder)})
          """);
            return _parseComicListResult(res, "next");
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        }

        return retryZone(func);
      };
    }

    Future<Res<Map<String, String>>> Function([String? comicId])? loadFolders;

    Future<Res<bool>> Function(String name)? addFolder;

    Future<Res<bool>> Function(String key)? deleteFolder;

    if (multiFolder) {
      loadFolders = ([String? comicId]) async {
        Future<Res<Map<String, String>>> func() async {
          try {
            var res = await JsEngine().runReadCode("""
            ComicSource.sources.$_key.favorites.loadFolders(${jsonEncode(comicId)})
          """);
            List<String>? subData;
            if (res["favorited"] != null) {
              subData = List.from(res["favorited"]);
            }
            return Res(Map.from(res["folders"]), subData: subData);
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        }

        return retryZone(func);
      };
      if (_checkExists("favorites.addFolder")) {
        addFolder = (name) async {
          try {
            await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.addFolder(${jsonEncode(name)})
          """);
            return const Res(true);
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      }
      if (_checkExists("favorites.deleteFolder")) {
        deleteFolder = (key) async {
          try {
            await JsEngine().runCode("""
            ComicSource.sources.$_key.favorites.deleteFolder(${jsonEncode(key)})
          """);
            return const Res(true);
          } catch (e, s) {
            Log.error("Network", "$e\n$s");
            return Res.error(e.toString());
          }
        };
      }
    }

    return FavoriteData(
      key: _key!,
      title: _name!,
      multiFolder: multiFolder,
      loadComic: loadComic,
      loadNext: loadNext,
      loadFolders: loadFolders,
      addFolder: addFolder,
      deleteFolder: deleteFolder,
      addOrDelFavorite: addOrDelFavFunc,
      isOldToNewSort: isOldToNewSort,
      singleFolderForSingleComic: singleFolderForSingleComic ?? false,
    );
  }

  CommentsLoader? _parseCommentsLoader() {
    if (!_checkExists("comic.loadComments")) return null;
    return (id, subId, page, replyTo) async {
      try {
        var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadComments(
            ${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(page)}, ${jsonEncode(replyTo)})
        """);
        final result = normalizeComicSourceCommentsResult(res);
        if (result == null) throw "Invalid data";
        return Res(result.comments, subData: result.data["maxPage"]);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  SendCommentFunc? _parseSendCommentFunc() {
    if (!_checkExists("comic.sendComment")) return null;
    return (id, subId, content, replyTo) async {
      Future<Res<bool>> func() async {
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.comic.sendComment(
              ${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(content)}, ${jsonEncode(replyTo)})
          """);
          return const Res(true);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      }

      var res = await func();
      if (res.error && res.errorMessage!.contains("Login expired")) {
        var reLoginRes = await ComicSource.find(_key!)!.reLogin();
        if (!reLoginRes) {
          return const Res.error("Login expired and re-login failed");
        } else {
          return func();
        }
      }
      return res;
    };
  }

  ReplyCommentFunc? _parseReplyCommentFunc() {
    if (!_checkExists("comic.replyComment")) return null;
    return (id, subId, content, parentId, replyId) async {
      try {
        await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.replyComment(
            ${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(content)}, ${jsonEncode(parentId)}, ${jsonEncode(replyId)})
        """);
        return const Res(true);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  ChapterCommentsLoader? _parseChapterCommentsLoader() {
    if (!_checkExists("comic.loadChapterComments")) return null;
    return (comicId, epId, page, replyTo) async {
      try {
        var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadChapterComments(
            ${jsonEncode(comicId)}, ${jsonEncode(epId)}, ${jsonEncode(page)}, ${jsonEncode(replyTo)})
        """);
        final result = normalizeComicSourceCommentsResult(res);
        if (result == null) throw "Invalid data";
        return Res(result.comments, subData: result.data["maxPage"]);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  SendChapterCommentFunc? _parseSendChapterCommentFunc() {
    if (!_checkExists("comic.sendChapterComment")) return null;
    return (comicId, epId, content, replyTo) async {
      Future<Res<bool>> func() async {
        try {
          await JsEngine().runCode("""
            ComicSource.sources.$_key.comic.sendChapterComment(
              ${jsonEncode(comicId)}, ${jsonEncode(epId)}, ${jsonEncode(content)}, ${jsonEncode(replyTo)})
          """);
          return const Res(true);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      }

      var res = await func();
      if (res.error && res.errorMessage!.contains("Login expired")) {
        var reLoginRes = await ComicSource.find(_key!)!.reLogin();
        if (!reLoginRes) {
          return const Res.error("Login expired and re-login failed");
        } else {
          return func();
        }
      }
      return res;
    };
  }

  GetImageLoadingConfigFunc? _parseImageLoadingConfigFunc() {
    if (!_checkExists("comic.onImageLoad")) {
      return null;
    }
    return (imageKey, comicId, ep, {ComicImageLoadTarget? target}) async {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.comic.onImageLoad(
            ${jsonEncode(imageKey)}, ${jsonEncode(comicId)}, ${jsonEncode(ep)}, ${jsonEncode(target?.toJson())})
        """);
      if (res is Future) {
        res = await res;
      }
      final config = normalizeComicSourceLoadingConfig(res);
      if (config == null) {
        Log.error("Network", "function onImageLoad return invalid data");
        throw "function onImageLoad return invalid data";
      }
      return config;
    };
  }

  GetThumbnailLoadingConfigFunc? _parseThumbnailLoadingConfigFunc() {
    if (!_checkExists("comic.onThumbnailLoad")) {
      return null;
    }
    return (imageKey) {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.comic.onThumbnailLoad(${jsonEncode(imageKey)})
        """);
      final config = normalizeComicSourceLoadingConfig(res);
      if (config == null) {
        Log.error("Network", "function onThumbnailLoad return invalid data");
        throw "function onThumbnailLoad return invalid data";
      }
      return config;
    };
  }

  ComicThumbnailLoader? _parseThumbnailLoader() {
    if (!_checkExists("comic.loadThumbnails")) {
      return null;
    }
    return (id, next) async {
      try {
        var res = await JsEngine().runReadCode("""
          ComicSource.sources.$_key.comic.loadThumbnails(${jsonEncode(id)}, ${jsonEncode(next)})
        """);
        final result = normalizeComicSourceStringListResult(res, 'thumbnails');
        if (result == null) throw "Invalid data";
        return Res(result.items, subData: result.data['next']);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  LikeOrUnlikeComicFunc? _parseLikeFunc() {
    if (!_checkExists("comic.likeComic")) {
      return null;
    }
    return (id, isLiking) async {
      try {
        await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.likeComic(${jsonEncode(id)}, ${jsonEncode(isLiking)})
        """);
        return const Res(true);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  VoteCommentFunc? _parseVoteCommentFunc() {
    if (!_checkExists("comic.voteComment")) {
      return null;
    }
    return (id, subId, commentId, isUp, isCancel) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.voteComment(${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(commentId)}, ${jsonEncode(isUp)}, ${jsonEncode(isCancel)})
        """);
        return Res(res is num ? res.toInt() : 0);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  LikeCommentFunc? _parseLikeCommentFunc() {
    if (!_checkExists("comic.likeComment")) {
      return null;
    }
    return (id, subId, commentId, isLiking) async {
      try {
        var res = await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.likeComment(${jsonEncode(id)}, ${jsonEncode(subId)}, ${jsonEncode(commentId)}, ${jsonEncode(isLiking)})
        """);
        return Res(res is num ? res.toInt() : 0);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  Map<String, Map<String, dynamic>> _parseSettings() {
    return loadComicSourceSettings(_key!) ?? {};
  }

  RegExp? _parseIdMatch() {
    if (!_checkExists("comic.idMatch")) {
      return null;
    }
    return RegExp(_getValue("comic.idMatch"));
  }

  Map<String, Map<String, String>>? _parseTranslation() {
    if (!_checkExists("translation")) {
      return null;
    }
    var data = _getValue("translation");
    var res = <String, Map<String, String>>{};
    for (var e in data.entries) {
      res[e.key] = Map<String, String>.from(e.value);
    }
    return res;
  }

  HandleClickTagEvent? _parseClickTagEvent() {
    if (!_checkExists("comic.onClickTag")) {
      return null;
    }
    return (namespace, tag) {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.comic.onClickTag(${jsonEncode(namespace)}, ${jsonEncode(tag)})
        """);
      if (res is! Map) {
        return null;
      }
      var r = Map<String, dynamic>.from(res);
      r.removeWhere((key, value) => value == null);
      return PageJumpTarget.parse(_key!, r);
    };
  }

  TagSuggestionSelectFunc? _parseTagSuggestionSelectFunc() {
    if (!_checkExists("search.onTagSuggestionSelected")) {
      return null;
    }
    return (namespace, tag) {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.search.onTagSuggestionSelected(
            ${jsonEncode(namespace)}, ${jsonEncode(tag)})
        """);
      return res is String ? res : "$namespace:$tag";
    };
  }

  LinkHandler? _parseLinkHandler() {
    if (!_checkExists("comic.link")) {
      return null;
    }
    List<String> domains = List.from(_getValue("comic.link.domains"));
    linkToId(String link) {
      var res = JsEngine().runCode("""
          ComicSource.sources.$_key.comic.link.linkToId(${jsonEncode(link)})
        """);
      return res as String?;
    }

    return LinkHandler(domains, linkToId);
  }

  StarRatingFunc? _parseStarRatingFunc() {
    if (!_checkExists("comic.starRating")) {
      return null;
    }
    return (id, rating) async {
      try {
        await JsEngine().runCode("""
          ComicSource.sources.$_key.comic.starRating(${jsonEncode(id)}, ${jsonEncode(rating)})
        """);
        return const Res(true);
      } catch (e, s) {
        Log.error("Network", "$e\n$s");
        return Res.error(e.toString());
      }
    };
  }

  ArchiveDownloader? _parseArchiveDownloader() {
    if (!_checkExists("comic.archive")) {
      return null;
    }
    return ArchiveDownloader(
      (cid) async {
        try {
          var res = await JsEngine().runReadCode("""
              ComicSource.sources.$_key.comic.archive.getArchives(${jsonEncode(cid)})
            """);
          final archives = normalizeComicSourceArchiveList(res);
          if (archives == null) throw "Invalid data";
          return Res(archives);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      },
      (cid, aid) async {
        try {
          var res = await JsEngine().runReadCode("""
              ComicSource.sources.$_key.comic.archive.getDownloadUrl(${jsonEncode(cid)}, ${jsonEncode(aid)})
            """);
          final url = normalizeComicSourceArchiveDownloadUrl(res);
          if (url == null) throw "Invalid data";
          return Res(url);
        } catch (e, s) {
          Log.error("Network", "$e\n$s");
          return Res.error(e.toString());
        }
      },
    );
  }
}
