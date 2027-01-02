import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:venera_plus/features/bangumi/bangumi.dart'
    show BangumiMetadataHints;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/opencc.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';
import 'package:venera_plus/network/request_scope.dart';

import '../remote_library_engine.dart';
import 'organization_plan.dart';
import 'organization_session.dart';

enum ExistingMetadataPolicy { keep, basicOnly, enrich }

/// 整理只向书库借用匹配器。写入、备份和重新绑定仍由确认后的整理流程负责。
class OrganizationMetadataLookup {
  OrganizationMetadataLookup(
    this.session,
    List<RemoteEntry> entries, {
    this.existing = ExistingMetadataPolicy.basicOnly,
  }) : _files = {
         for (final entry in entries)
           if (entry.name.toLowerCase().endsWith('metadata.json') ||
               entry.name.toLowerCase().endsWith('metadata.json.bak'))
             entry.path.toLowerCase(): entry,
       };

  final OrganizationSession session;
  final ExistingMetadataPolicy existing;
  final Map<String, RemoteEntry> _files;

  bool _canEnrich(OrganizationWork work, RemoteEntry source) =>
      existing != ExistingMetadataPolicy.keep &&
      work.files.contains(source) &&
      !_files.containsKey('${source.path.toLowerCase()}.bak') &&
      session.canMove(source);

  /// 只选择作品自己拥有的资料。没有选择、没有匹配或查询失败时均不生成占位文件。
  List<OrganizationWork> candidates(Iterable<OrganizationProposal> plans) {
    final result = <OrganizationWork>[];
    for (final plan in plans) {
      final work = plan.work;
      work.requireMatchedMetadata = true;
      final path = plan.sourceMetadataPath?.toLowerCase();
      final source = _files[path];
      if (plan.conflicts.isNotEmpty ||
          source == null &&
              plan.originalMetadata == null &&
              plan.metadata == null ||
          source != null && !_canEnrich(work, source)) {
        work.metadataStatus = OrganizationMetadataStatus.kept;
        continue;
      }
      work.metadataStatus = OrganizationMetadataStatus.pending;
      result.add(work);
    }
    return result;
  }

  Future<void> match(
    Iterable<OrganizationProposal> plans,
    Set<String> selected,
    CancelToken token,
    void Function(int done, int total) onProgress,
  ) async {
    final scope = RequestScope();
    unawaited(token.whenCancel.then((_) => scope.cancel()));
    var done = 0;
    try {
      for (final plan in plans) {
        final work = plan.work;
        if (!selected.contains(work.id)) continue;
        if (token.isCancelled) return;
        onProgress(++done, selected.length);
        if (plan.conflicts.isNotEmpty) {
          work.metadataStatus = OrganizationMetadataStatus.kept;
          continue;
        }
        final source = _files[plan.sourceMetadataPath?.toLowerCase()];
        try {
          ComicMetaData? previous;
          if (source != null) {
            if (_canEnrich(work, source)) {
              previous = await session.readOrganizationMetadata(source, token);
            }
            if (token.isCancelled) return;
            if (previous == null ||
                existing == ExistingMetadataPolicy.basicOnly &&
                    (previous.tags.isNotEmpty ||
                        previous.description.trim().isNotEmpty)) {
              work.metadataStatus = OrganizationMetadataStatus.kept;
              continue;
            }
            // 可识别目录索引和繁简差异，但不要把另一部作品的 ID 写进已有资料。
            await OpenCC.init();
            if (token.isCancelled) return;
            final key = BangumiMetadataHints.chineseKey(work.title);
            if (key.isEmpty ||
                BangumiMetadataHints.chineseKey(previous.title) != key &&
                    !BangumiMetadataHints.parse(
                      previous.title,
                    ).names.any((name) => name.chineseKey == key)) {
              work.metadataStatus = OrganizationMetadataStatus.kept;
              continue;
            }
          }
          final match = await scope.run(
            () => RemoteLibrarySource.lookupOrganizationMetadata(
              RemoteLibraryMetadataInput(
                title: work.title,
                manual: true,
                authors: [if (work.author.isNotEmpty) work.author],
              ),
            ),
          );
          if (token.isCancelled) return;
          if (match == null ||
              (match.bangumiSubjectId ?? 0) <= 0 ||
              match.title.trim().isEmpty) {
            work.metadataStatus = OrganizationMetadataStatus.noMatch;
            continue;
          }
          final oldAuthor = previous?.author ?? '';
          final oldDescription = previous?.description ?? '';
          work.metadata = ComicMetaData(
            title:
                previous != null &&
                    (previous.tags.isNotEmpty ||
                        oldDescription.trim().isNotEmpty)
                ? previous.title
                : match.title,
            author: oldAuthor.trim().isNotEmpty
                ? oldAuthor
                : match.author.trim().isNotEmpty
                ? match.author
                : work.author,
            description: oldDescription.trim().isNotEmpty
                ? oldDescription
                : match.description,
            tags: {...?previous?.tags, ...match.tags}.toList(),
            bangumiSubjectId: match.bangumiSubjectId,
          );
          work.metadataSource = source;
          work.metadataStatus = OrganizationMetadataStatus.matched;
        } on Exception {
          if (token.isCancelled) return;
          work.metadataStatus = OrganizationMetadataStatus.failed;
        } on StateError {
          if (token.isCancelled) return;
          work.metadataStatus = OrganizationMetadataStatus.failed;
        }
      }
    } finally {
      scope.dispose();
    }
  }
}
