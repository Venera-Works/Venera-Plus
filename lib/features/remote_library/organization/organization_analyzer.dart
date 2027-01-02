import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:venera_plus/features/ai/ai.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart'
    show BangumiMetadataHints;
import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/foundation/opencc.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

import '../remote_comic_work.dart';
import 'organization_plan.dart';

part 'organization_ai.dart';
part 'organization_ai_layout.dart';
part 'organization_naming.dart';

String _parent(String path) => path.substring(
  0,
  path.lastIndexOf('/', path.length - (path.endsWith('/') ? 2 : 1)) + 1,
);

String _folderName(String path) =>
    path == '/' ? '' : path.substring(_parent(path).length, path.length - 1);

final _invalid = RegExp(
  r'[\x00-\x1f\x7f<>:"/\\|?*%#\u202a-\u202e\u2066-\u2069]',
);
final _reserved = RegExp(
  r'^(?:CON|NUL|PRN|AUX|COM[1-9]|LPT[1-9])(?:\.|$)',
  caseSensitive: false,
);

bool validOrganizationTitle(String text) =>
    text.isNotEmpty &&
    text.trim() == text &&
    !text.startsWith('.') &&
    !text.endsWith('.') &&
    !_invalid.hasMatch(text) &&
    !_reserved.hasMatch(text) &&
    utf8.encode(text).length <= 180 &&
    comicSeriesKey(text).isNotEmpty;

String? _attachmentPrefix(String name) {
  if (name == 'metadata.json' || isNamedComicCover(name)) return '';
  if (name.endsWith('.metadata.json')) {
    return name.substring(0, name.length - '.metadata.json'.length);
  }
  if (isSidecarComicCover(name)) {
    final stem = comicFileStem(name);
    return stem.substring(0, stem.length - '.cover'.length);
  }
  return null;
}

class _Folder {
  _Folder(this.path, this.root);
  final String path;
  final String root;
  final children = <String>[];
  final archives = <RemoteEntry>[];
  final pages = <RemoteEntry>[];
  final attachments = <String, List<RemoteEntry>>{};
  String get name => _folderName(path);
  bool get marked =>
      attachments['']?.any(
        (file) => file.name.toLowerCase() == 'metadata.json',
      ) ??
      false;

  void add(RemoteEntry file) {
    if (isIgnoredComicStorageEntry(file.name)) return;
    if (file.isDirectory) {
      children.add(file.path);
    } else if (isComicVolumeFileName(file.name)) {
      archives.add(file);
    } else if (isComicImageFileName(file.name) &&
        !isComicCoverFileName(file.name)) {
      pages.add(file);
    } else {
      final prefix = _attachmentPrefix(file.name.toLowerCase());
      if (prefix != null) (attachments[prefix] ??= []).add(file);
    }
  }
}

/// 清单只读。推断、AI 建议和人工修改都需重新编译成文件级方案。
class OrganizationAnalyzer {
  OrganizationAnalyzer(this.entries, this.roots, this.libraryRoots) {
    final scanRoots = roots.toSet();
    final folders = <String, _Folder>{
      for (final root in roots) root: _Folder(root, root),
    };
    for (final entry in entries) {
      final path = entry.path;
      if (!path.startsWith('/') || path == '/' || scanRoots.contains(path)) {
        continue;
      }
      final directory = _parent(path);
      // 正常扫描先列父目录；仅乱序到达的条目需要沿路径向上找根。
      final root =
          folders[directory]?.root ??
          organizationRootForDirectory(directory, scanRoots);
      if (root == null) continue;
      final key =
          (entry.isDirectory ? path.substring(0, path.length - 1) : path)
              .toLowerCase();
      if (!_existing.add(key)) _ambiguous.add(key);
      if (!entry.isDirectory) _files.add(key);
      if (entry.organizationBlocked) continue;
      if (path
          .substring(root.length)
          .split('/')
          .any(isIgnoredComicStorageEntry)) {
        continue;
      }
      (folders[directory] ??= _Folder(directory, root)).add(entry);
      if (entry.isDirectory) folders[path] ??= _Folder(path, root);
    }

    final processed = <String>{};
    for (final folder in folders.values) {
      if (folder.children.isEmpty || folder.pages.isNotEmpty) {
        continue;
      }
      final children = folder.children.map((path) => folders[path]!).toList();
      if (children.any(
        (child) =>
            child.children.isNotEmpty ||
            child.pages.isNotEmpty && child.archives.isNotEmpty,
      )) {
        continue;
      }
      final inLibraryRoot = libraryRoots.contains(folder.path);
      if (!inLibraryRoot &&
          folder.archives.isEmpty &&
          children.any((child) => child.pages.isNotEmpty) &&
          children.every(
            (child) =>
                child.archives.isEmpty &&
                !child.marked &&
                (child.pages.isEmpty ||
                    folder.marked ||
                    isRemoteComicChapterName(child.name)),
          )) {
        _images(
          folder,
          children.where((child) => child.pages.isNotEmpty).toList(),
        );
      } else if (children.every(
            (child) =>
                child.pages.isEmpty &&
                (!inLibraryRoot && folder.marked ||
                    isRemoteComicEditionDirectory(
                      child.name,
                      parent: folder.name,
                    )),
          ) &&
          children.fold(
                folder.archives.length,
                (n, child) => n + child.archives.length,
              ) >=
              2 &&
          (!inLibraryRoot && folder.marked ||
              [folder, ...children].every(
                (item) =>
                    item.archives.isEmpty ||
                    _sameSeries(item.archives, folder.name),
              ))) {
        // 空版本目录不提供卷证据，也不应让相邻版本被拆成独立作品。
        _directoryWork(
          folder,
          children.where((child) => child.archives.isNotEmpty).toList(),
        );
      } else {
        continue;
      }
      processed.add(folder.path);
      processed.addAll(folder.children);
    }

    for (final folder in folders.values) {
      if (processed.contains(folder.path)) continue;
      if (folder.pages.isNotEmpty &&
          folder.archives.isEmpty &&
          folder.children.isEmpty &&
          !libraryRoots.contains(folder.path) &&
          !isRemoteComicChapterName(folder.name)) {
        _images(folder, const []);
      } else if (folder.archives.isNotEmpty) {
        _archives(folder);
      }
    }
    final titles = <(String, String), OrganizationWork>{};
    for (final work in works) {
      final key = (work.directory, comicSeriesKey(work.title));
      final previous = titles[key];
      if (previous != null) previous.review = work.review = true;
      titles[key] = work;
      final issues = _numberIssues(work);
      work.review |=
          !validOrganizationTitle(work.title) ||
          work.volumes.any(_unclearName) ||
          issues.missing.isNotEmpty ||
          issues.duplicates.isNotEmpty;
    }
    final known = {
      for (final work in works)
        for (final file in work.files) file.path,
    };
    retained = entries
        .where((entry) => !entry.isDirectory && !known.contains(entry.path))
        .toList();
  }

  final List<RemoteEntry> entries;
  final List<String> roots;
  final List<String> libraryRoots;
  final works = <OrganizationWork>[];
  late final List<RemoteEntry> retained;
  final _existing = <String>{};
  final _files = <String>{};
  final _ambiguous = <String>{};
  late final _unassignedAttachments = {
    for (final file in retained)
      if (_attachmentPrefix(file.name.toLowerCase()) == '')
        _parent(file.path): file.path,
  };
  // 按实际路径查找可用目录。大小写不同的同名目录、快捷方式均不能作为落点。
  late final _layoutDirectories = () {
    final directories = <String, List<RemoteEntry>>{
      for (final root in roots) root: [],
      for (final entry in entries)
        if (entry.isDirectory && !entry.organizationBlocked) entry.path: [],
    };
    for (final entry in entries) {
      directories[_parent(entry.path)]?.add(entry);
    }
    return directories;
  }();
  int _nextId = 0;

  void _images(_Folder folder, List<_Folder> chapters) {
    works.add(
      OrganizationWork(
        id: 'w${_nextId++}',
        root: folder.root,
        directory: folder.path,
        title: folder.name,
        directoryWork: true,
        volumes: [],
        images: [
          ...folder.pages,
          for (final chapter in chapters) ...[
            ...chapter.pages,
            ...?chapter.attachments[''],
          ],
        ],
        shared: folder.attachments[''] ?? const [],
        review: chapters.isEmpty && folder.pages.length < 2,
      ),
    );
  }

  bool _sameSeries(List<RemoteEntry> files, String directoryName) {
    final keys = <String>{};
    var numbered = false;
    for (final entry in files) {
      final number = ComicVolumeName.parse(entry.name, inferSerial: true);
      if (!number.numbered && !number.special) return false;
      numbered |= number.numbered;
      if (number.series.isNotEmpty) {
        keys.add(comicSeriesKey(number.series));
      } else if (number.numbered && number.unit.isEmpty) {
        keys.add(comicSeriesKey(directoryName));
      }
    }
    return numbered && keys.length <= 1;
  }

  OrganizationVolume _volume(
    _Folder folder,
    RemoteEntry file, {
    String edition = '',
  }) => OrganizationVolume(
    file,
    edition,
    folder.attachments[file.name.toLowerCase()] ?? const [],
    _parseVolume(file.name),
  );

  void _directoryWork(_Folder folder, List<_Folder> editions) {
    works.add(
      OrganizationWork(
        id: 'w${_nextId++}',
        root: folder.root,
        directory: folder.path,
        title: folder.name,
        directoryWork: true,
        volumes: [
          for (final file in folder.archives) _volume(folder, file),
          for (final edition in editions)
            for (final file in edition.archives)
              _volume(edition, file, edition: edition.name),
        ],
        shared: [
          ...?folder.attachments[''],
          for (final edition in editions) ...?edition.attachments[''],
        ],
        review:
            folder.marked ||
            editions.isNotEmpty ||
            folder.archives.any((file) {
              final number = ComicVolumeName.parse(
                file.name,
                inferSerial: true,
              );
              return number.series.isNotEmpty &&
                  comicSeriesKey(number.series) != comicSeriesKey(folder.name);
            }),
      ),
    );
  }

  void _archives(_Folder folder) {
    final files = folder.archives;
    final leaf = folder.children.isEmpty && folder.pages.isEmpty;
    final inLibraryRoot = libraryRoots.contains(folder.path);
    // 扫描器按目录聚合后，目录封面和已有元数据必须随整部作品保留。
    if (files.length >= 2 &&
        leaf &&
        !inLibraryRoot &&
        (folder.marked || _sameSeries(files, folder.name))) {
      _directoryWork(folder, const []);
      return;
    }
    final families = <String, List<OrganizationVolume>>{};
    for (final file in files) {
      final volume = _volume(folder, file);
      final number = volume.number;
      final original = ComicVolumeName.parse(file.name, inferSerial: true);
      // 与扫描器的平铺归组一致：显式卷号用原系列，裸数字独立。
      // 额外识别出的括号编号只参与整理建议，不能改变原元数据的归属。
      final String key;
      if (original.numbered &&
          (original.series.isNotEmpty || original.unit.isNotEmpty)) {
        key = 'series:${comicSeriesKey(original.series)}';
      } else if (number.numbered && number.series.isNotEmpty) {
        final title = _withEdition(number.series, _stem(file.name));
        key = 'suggestion:${comicSeriesKey(title)}';
      } else {
        key = 'file:${file.path}';
      }
      (families[key] ??= []).add(volume);
    }
    for (final entry in families.entries) {
      final volumes = entry.value;
      final first = volumes.first;
      final number = first.number;
      final inferred = entry.key.startsWith('suggestion:');
      String? family;
      if (volumes.length > 1 && !inferred) {
        // 同系列可能有不同空格、大小写或分隔符。书库以自然排序首卷的
        // 系列名匹配共享资料，这里只选取前缀，不改变清单及分卷顺序。
        var series = number.series;
        if (volumes.any((volume) => volume.number.series != series)) {
          final earliest = volumes.reduce(
            (a, b) =>
                compareComicFileNames(a.file.name, b.file.name) <= 0 ? a : b,
          );
          series = earliest.number.series;
        }
        family = series.isEmpty ? folder.name : series;
      }
      final useDirectory =
          files.length == 1 &&
          leaf &&
          !inLibraryRoot &&
          number.numbered &&
          number.series.isEmpty;
      final title =
          family ??
          (inferred && volumes.length > 1
              ? _withEdition(number.series, _stem(first.file.name))
              : useDirectory
              ? folder.name
              : _stem(first.file.name));
      works.add(
        OrganizationWork(
          id: 'w${_nextId++}',
          root: folder.root,
          directory: folder.path,
          title: title,
          family: family,
          uncertainDirectory: inferred && volumes.length > 1,
          volumes: volumes,
          shared: family == null
              ? const []
              : folder.attachments[family.toLowerCase()] ?? const [],
          review:
              inferred ||
              number.series.isEmpty && number.unit.isNotEmpty ||
              folder.marked ||
              folder.pages.isNotEmpty ||
              number.numbered && (family == null || number.unit.isEmpty),
        ),
      );
    }
  }

  /// 仅在用户开启版本归档后调用。整组核对成功才替换原方案，已有目录不拆分。
  void groupEditions() {
    final tagged = <String>{};
    final shared = <String>{};
    for (final file in entries) {
      if (file.isDirectory) continue;
      if (isComicVolumeFileName(file.name)) {
        if (_editionTag.hasMatch(file.name) && _edition.hasMatch(file.name)) {
          tagged.add(_parent(file.path));
        }
        continue;
      }
      final prefix = _attachmentPrefix(file.name.toLowerCase());
      if (prefix == null) continue;
      // 原单卷的附件带完整扩展名，仍由 volume.companions 随卷移动。
      final base = prefix.replaceAll(_editionTag, ' ').trim();
      shared.add('${_parent(file.path)}$base'.toLowerCase());
    }

    if (tagged.isEmpty) return;
    final groups = <(String, String), List<OrganizationWork>>{};
    final rejected = <(String, String)>{};
    final labels = <OrganizationVolume, String>{};
    for (final work in works) {
      final directory = work.directory;
      if (work.smartLayout ||
          work.analyzedByAi && !work.suggested ||
          !tagged.contains(directory) ||
          work.directoryWork ||
          work.volumes.isEmpty ||
          shared.contains(directory.toLowerCase()) ||
          directory != '/' &&
              isRemoteComicEditionDirectory(
                _folderName(directory),
                parent: _folderName(_parent(directory)),
              )) {
        continue;
      }
      final titles = <String>{};
      var eligible = work.canRegroup;
      for (final volume in work.volumes) {
        final evidence = _editionEvidence(volume);
        if (evidence == null) {
          eligible = false;
          continue;
        }
        labels[volume] = evidence.edition;
        titles.add(evidence.title);
      }
      if (!eligible || titles.length != 1) {
        for (final title in titles) {
          rejected.add((directory, title));
        }
        continue;
      }
      (groups[(directory, titles.single)] ??= []).add(work);
    }

    final merged = <OrganizationWork>{};
    for (final entry in groups.entries) {
      final (directory, title) = entry.key;
      final target = '$directory$title'.toLowerCase();
      if (rejected.contains(entry.key) ||
          shared.contains(target) ||
          _existing.contains(target)) {
        continue;
      }
      final originals = entry.value;
      if (originals.length == 1 && originals.single.volumes.length < 2) {
        continue;
      }
      final authors = originals
          .map((work) => work.author)
          .where((author) => author.isNotEmpty)
          .toSet();
      if (authors.length > 1) continue;

      final editions = <String, String>{};
      final numbers = <(String, int)>{};
      final volumes = originals.expand((work) => work.volumes);
      final ambiguous = volumes.any((volume) {
        final label = labels[volume]!;
        final key = _editionKey(label);
        final previous = editions.putIfAbsent(key, () => label);
        return previous != label || !numbers.add((key, volume.number.first!));
      });
      if (ambiguous || editions.length < 2) continue;

      final first = originals.first;
      final grouped = volumes.toList();
      for (final volume in grouped) {
        volume.edition = labels[volume]!;
      }
      first.volumes
        ..clear()
        ..addAll(grouped);
      first.title = title;
      first.author = authors.firstOrNull ?? '';
      first.suggested = originals.any((work) => work.suggested);
      first.review = true;
      // 仅把同一原系列分到不同版本子目录时，不移动仍可给原系列补一份资料。
      first.regrouped |= originals.length > 1;
      first.move = first.create = false;
      merged.addAll(originals.skip(1));
    }
    works.removeWhere(merged.contains);
  }

  // 从一卷扩为多卷或手改卷号时才去掉旧卷号，保留用户已编辑的书名。
  void _useSeriesTitle(OrganizationWork work) {
    if (work.volumes.length != 1) return;
    final volume = work.volumes.single;
    final stem = _stem(volume.file.name);
    final number = volume.number;
    if (work.title != stem ||
        !number.numbered ||
        number.series.isEmpty ||
        _special.hasMatch(stem)) {
      return;
    }
    work.title = number.unit.isEmpty
        ? _withEdition(number.series, stem)
        : number.series;
  }

  /// 以文件名为准，AI 补充的单位和用户上次的校对都不算原始单位。
  static bool canEditUnit(OrganizationVolume volume) {
    if (!volume.canEditSerial || !volume.number.numbered) return false;
    final original = _parseVolume(volume.file.name);
    return original.unit.isEmpty &&
        !original.special &&
        original.fraction.isEmpty &&
        original.first == original.last;
  }

  /// 仅智能归档允许更正推断的单位，原文件中明确标注的卷、话、章不能改写。
  bool setSerial(
    OrganizationWork work,
    OrganizationVolume volume,
    String value, {
    String? unit,
  }) {
    if (!work.volumes.contains(volume) ||
        !volume.canEditSerial ||
        unit != null &&
            (!work.smartLayout ||
                !const {'卷', '话', '章'}.contains(unit) ||
                !canEditUnit(volume)) ||
        !RegExp(r'^\d{1,5}$').hasMatch(value)) {
      return false;
    }
    final first = int.parse(value);
    final old = volume.number;
    _useSeriesTitle(work);
    volume.correctedSerial = value;
    volume.number = ComicVolumeName(
      series: old.numbered ? old.series : work.title,
      title: value,
      unit: unit ?? old.unit,
      first: first,
      last: first,
    );
    work.review = true;
    work.move = work.create = work.suggested = false;
    return true;
  }

  /// 改归属仅开放给同一平铺目录的文件，不拆分整部作品的附属资料。
  void reassign(
    OrganizationWork source,
    OrganizationVolume volume,
    String title,
  ) {
    if (!source.canRegroup ||
        !source.volumes.contains(volume) ||
        !validOrganizationTitle(title)) {
      return;
    }
    final targets = works
        .where(
          (work) =>
              work.directory == source.directory &&
              work.title == title &&
              work.canRegroup,
        )
        .take(2)
        .toList();
    if (targets.length > 1) return;
    final target = targets.firstOrNull;
    if (target == source) return;
    source.volumes.remove(volume);
    if (source.volumes.isEmpty) works.remove(source);
    final destination =
        target ??
        OrganizationWork(
          id: 'w${_nextId++}',
          root: source.root,
          directory: source.directory,
          title: title,
          volumes: [],
        );
    if (target == null) works.add(destination);
    _useSeriesTitle(destination);
    destination.volumes.add(volume);
    for (final work in [source, destination]) {
      work.review = true;
      work.move = false;
      work.create = false;
      work.suggested = false;
      work.regrouped = true;
    }
  }

  List<OrganizationProposal> compile(
    OrganizationMode mode, {
    OrganizationNaming naming = OrganizationNaming.original,
    bool renameFiles = true,
    bool createMetadata = true,
  }) {
    final result = <OrganizationProposal>[];
    final targets = <String, Set<String>>{};
    final sources = <String, Set<String>>{};
    final folders = <String, Set<String>>{};
    final titles = <String, OrganizationProposal>{};
    final plannedParents = <String, Set<String>>{};
    void claim(
      Map<String, Set<String>> index,
      String path,
      Set<String> conflicts,
    ) {
      final key = path.toLowerCase();
      final previous = index[key];
      if (previous != null) {
        previous.add(path);
        conflicts.add(path);
      } else {
        index[key] = conflicts;
      }
    }

    for (final work in works) {
      final plan = _compileWork(
        work,
        mode,
        naming,
        keepNames: mode == OrganizationMode.full && !renameFiles,
        createMetadata: createMetadata,
      );
      result.add(plan);
      final titleKey = '${work.directory}${comicSeriesKey(work.title)}'
          .toLowerCase();
      final similar = titles[titleKey];
      if (similar != null) {
        similar.duplicate = true;
        plan.duplicate = true;
      }
      titles[titleKey] = plan;
      for (final file in work.files) {
        claim(sources, file.path, plan.conflicts);
        if (_ambiguous.contains(file.path.toLowerCase())) {
          plan.conflicts.add(file.path);
        }
      }
      final directory = plan.destinationDirectory;
      if (directory != null &&
          mode == OrganizationMode.full &&
          work.smartLayout) {
        claim(folders, directory, plan.moveConflicts);
        if (plan.moves.isNotEmpty) _checkLayoutDirectory(plan, directory);
      } else if (directory != null && directory != work.directory) {
        claim(folders, directory, plan.moveConflicts);
        if (_existing.contains(
          directory.substring(0, directory.length - 1).toLowerCase(),
        )) {
          plan.moveConflicts.add(directory);
        }
      }
      for (final change in [
        ...plan.moves,
        ?plan.metadata,
        if (plan.originalMetadata?.destination != plan.metadata?.destination)
          ?plan.originalMetadata,
      ]) {
        final path = change.destination;
        final key = path.toLowerCase();
        final conflicts = path == plan.originalMetadata?.destination
            ? plan.conflicts
            : plan.moveConflicts;
        claim(targets, path, conflicts);
        if (!path.startsWith(work.root) ||
            _existing.contains(key) ||
            utf8.encode(path.substring(path.lastIndexOf('/') + 1)).length >
                255) {
          conflicts.add(path);
        }
        String parent = _parent(path);
        while (parent.length > work.root.length) {
          final folderKey = parent
              .substring(0, parent.length - 1)
              .toLowerCase();
          if (_files.contains(folderKey)) conflicts.add(parent);
          plannedParents[folderKey] = conflicts;
          parent = _parent(parent);
        }
      }
      // 备份和新建是同一项补全操作，原件仍参与普通随迁的路径冲突检查。
      if (createMetadata) plan.applyMetadataBackup();
    }
    for (final entry in plannedParents.entries) {
      final clash = targets[entry.key];
      if (clash == null) continue;
      clash.add(entry.key);
      entry.value.add(entry.key);
    }
    return result;
  }

  // 可以复用撤销后留下的空目录，也可以原地整理。其他作品的正文或资料不能混入。
  void _checkLayoutDirectory(OrganizationProposal proposal, String directory) {
    final work = proposal.work;
    final editions = <String, String>{};
    for (final volume in work.volumes) {
      final label = volume.edition;
      if (editions.putIfAbsent(label.toLowerCase(), () => label) != label) {
        proposal.moveConflicts.add('$directory$label/');
      }
    }
    if (directory != work.root &&
        !_existing.contains(
          directory.substring(0, directory.length - 1).toLowerCase(),
        )) {
      return;
    }
    final existing = _layoutDirectories[directory];
    if (existing == null) {
      proposal.moveConflicts.add(directory);
      return;
    }
    final owned = work.files.map((file) => file.path).toSet();
    final sources = {
      for (final volume in work.volumes) _parent(volume.file.path),
    };
    final original = work.directoryWork && directory == work.directory;
    for (final item in existing) {
      final edition = editions[item.name.toLowerCase()];
      if (item.organizationBlocked) {
        proposal.moveConflicts.add(item.path);
      } else if (!item.isDirectory) {
        if (!original && !owned.contains(item.path)) {
          proposal.moveConflicts.add(item.path);
        }
      } else if (edition != null && edition != item.name) {
        proposal.moveConflicts.add(item.path);
      } else if (edition != null || sources.contains(item.path)) {
        for (final file in _layoutDirectories[item.path]!) {
          if (file.organizationBlocked ||
              !owned.contains(file.path) &&
                  !(original && sources.contains(item.path))) {
            proposal.moveConflicts.add(file.path);
          }
        }
      } else if (!original) {
        proposal.moveConflicts.add(item.path);
      }
    }
  }

  OrganizationProposal _compileWork(
    OrganizationWork work,
    OrganizationMode mode,
    OrganizationNaming naming, {
    required bool keepNames,
    required bool createMetadata,
  }) {
    final proposal = OrganizationProposal(work);
    if (!validOrganizationTitle(work.title)) {
      proposal.conflicts.add(work.title);
      return proposal;
    }
    final folder = work.directory;
    final full = mode == OrganizationMode.full;
    final smart = full && work.smartLayout;
    var destination = folder;
    if (smart) {
      final selectedWork =
          !libraryRoots.contains(work.root) &&
          (work.directoryWork && folder == work.root ||
              _folderName(work.root) == work.title);
      destination = selectedWork ? work.root : '${work.root}${work.title}/';
    } else if (full) {
      if (work.directoryWork) {
        if (folder != work.root && _folderName(folder) != work.title) {
          destination = '${_parent(folder)}${work.title}/';
        }
      } else if (folder == work.root ||
          work.volumes.length > 1 ||
          _folderName(folder) != work.title) {
        destination = '$folder${work.title}/';
      }
    }
    proposal.destinationDirectory = destination;
    final issues = _numberIssues(work);
    proposal.missingNumbers.addAll(issues.missing);
    proposal.duplicateNumbers.addAll(issues.duplicates);
    proposal.duplicate = issues.duplicates.isNotEmpty;
    if (issues.missing.isNotEmpty || proposal.duplicate) work.review = true;
    late final content = jsonEncode(
      (work.metadata ??
              ComicMetaData(
                title: work.title,
                author: work.author,
                tags: const [],
              ))
          .toJson(),
    );
    OrganizationChange? create(String? path) {
      if (path == null ||
          work.requireMatchedMetadata && work.metadata == null ||
          _existing.contains(path.toLowerCase())) {
        return null;
      }
      return OrganizationChange(
        groupId: work.id,
        destination: path,
        content: content,
      );
    }

    void move(RemoteEntry entry, String path) {
      if (entry.path == path) return;
      proposal.moves.add(
        OrganizationChange(groupId: work.id, source: entry, destination: path),
      );
    }

    final single = work.volumes.length == 1;
    final rootWork = work.directoryWork && libraryRoots.contains(folder);
    final sourceMeta = work.directoryWork
        ? (rootWork ? null : '${folder}metadata.json')
        : single
        ? '${work.volumes.single.file.path}.metadata.json'
        : work.family == null
        ? null
        : '$folder${work.family}.metadata.json';
    proposal.sourceMetadataPath = proposal.targetMetadataPath = sourceMeta;
    // 原件缺失而备份仍在时，可能是上一次补全被中断。保留现场供用户恢复。
    if (sourceMeta != null &&
        !_existing.contains(sourceMeta.toLowerCase()) &&
        _existing.contains('${sourceMeta.toLowerCase()}.bak')) {
      proposal.conflicts.add('$sourceMeta.bak');
      return proposal;
    }
    if (createMetadata && !work.regrouped && !work.uncertainDirectory) {
      proposal.originalMetadata = create(sourceMeta);
    }
    if (mode == OrganizationMode.metadata) {
      proposal.metadata = proposal.originalMetadata;
      return proposal;
    }
    if (keepNames && !single && (!work.directoryWork || smart)) {
      // 新建元数据可单独取消。原名必须能让书库独立识别每个版本的分卷。
      final editions = <String, List<RemoteEntry>>{};
      for (final volume in work.volumes) {
        (editions[volume.edition] ??= []).add(volume.file);
      }
      if (editions.values.any((files) => !_sameSeries(files, work.title))) {
        proposal.moveConflicts.add(destination);
      }
    }
    String? targetMeta;
    String? singlePath;
    String? renamedFamily;
    var commonFamily = true;
    final classifications = <String, Set<String>>{};
    for (final volume in work.volumes) {
      final file = volume.file;
      final prefix = volume.edition.isEmpty
          ? destination
          : '$destination${volume.edition}/';
      if (smart) {
        if (!validOrganizationTitle(volume.edition) ||
            !isRemoteComicEditionDirectory(
              volume.edition,
              parent: work.title,
            ) ||
            !single && !volume.number.numbered) {
          proposal.moveConflicts.add(file.path);
        }
        (classifications[_parent(file.path)] ??= {}).add(prefix);
      }
      final name = keepNames
          ? file.name
          : '${smart ? _layoutStem(work, volume) : _targetStem(work, volume, naming)}'
                '${file.name.substring(_stem(file.name).length)}';
      final path = '$prefix$name';
      final number = volume.number;
      late final parsed = ComicVolumeName.parse(name, inferSerial: true);
      // “第1卷 第02话”会被书库读作第 1 卷。改名、归组和改号后都要核对
      // 实际读回的编号和单位，裸数字只允许与卷互换。
      if ((name != file.name ||
              work.regrouped ||
              volume.correctedSerial != null) &&
          number.numbered &&
          (parsed.first != number.first ||
              parsed.last != number.last ||
              parsed.fraction != number.fraction ||
              (parsed.unit.isEmpty ? '卷' : parsed.unit) !=
                  (number.unit.isEmpty ? '卷' : number.unit))) {
        proposal.moveConflicts.add(path);
      }
      if (mode == OrganizationMode.rename && !single && !work.directoryWork) {
        // 版标可能是书名的一部分。按最终名称核对平铺系列，再确定共享资料的前缀。
        renamedFamily ??= parsed.series;
        commonFamily &=
            parsed.numbered &&
            parsed.series.isNotEmpty &&
            comicSeriesKey(parsed.series) == comicSeriesKey(renamedFamily);
      }
      move(file, path);
      for (final sidecar in volume.companions) {
        move(
          sidecar,
          keepNames
              ? '$prefix${sidecar.name}'
              : '$path${sidecar.name.substring(file.name.length)}',
        );
      }
      if (single) {
        singlePath = path;
        targetMeta = '$path.metadata.json';
      }
    }

    if (smart) {
      if (!single) targetMeta = '${destination}metadata.json';
      // 未纳入作品的目录级资料不能擅自留在原地，更不能分配给其中一本书。
      for (final source in classifications.keys) {
        if (_unassignedAttachments[source] case final path?) {
          proposal.moveConflicts.add(path);
        }
        if (_unassignedAttachments[_parent(source)] case final path?
            when source != work.root) {
          proposal.moveConflicts.add(path);
        }
      }
      for (final file in work.shared) {
        final parent = _parent(file.path);
        final prefix = _attachmentPrefix(file.name.toLowerCase());
        if (parent == folder &&
            !rootWork &&
            (work.directoryWork && prefix == '' ||
                work.family != null && prefix == work.family!.toLowerCase())) {
          final name = prefix == ''
              ? file.name
              : file.name.substring(work.family!.length + 1);
          final base = single ? '$singlePath.' : destination;
          move(file, '$base$name');
        } else if (parent != folder &&
            prefix == '' &&
            classifications[parent]?.length == 1) {
          move(file, '${classifications[parent]!.single}${file.name}');
        } else {
          // 一个原分类被拆到多个目录时，不能猜测共享元数据或封面属于哪一份。
          proposal.moveConflicts.add(file.path);
        }
      }
    } else if (work.directoryWork) {
      if (!rootWork) targetMeta = '${destination}metadata.json';
      for (final file in work.images.followedBy(work.shared)) {
        move(file, '$destination${file.path.substring(folder.length)}');
      }
    } else if (!single) {
      if (!full && !commonFamily) {
        for (final sidecar in work.shared) {
          proposal.moveConflicts.add(sidecar.path);
        }
        return proposal;
      }
      final familyPath = full ? destination : '$destination$renamedFamily.';
      targetMeta = '${familyPath}metadata.json';
      for (final sidecar in work.shared) {
        move(
          sidecar,
          '$familyPath${sidecar.name.substring(work.family!.length + 1)}',
        );
      }
    }
    // 原件默认随书移动。用户选中补全时，由方案替换为备份与排他新建。
    if (targetMeta != null &&
        targetMeta != sourceMeta &&
        _existing.contains('${targetMeta.toLowerCase()}.bak')) {
      proposal.moveConflicts.add('$targetMeta.bak');
    }
    if (proposal.moves.isNotEmpty) proposal.targetMetadataPath = targetMeta;
    if (!smart && work.uncertainDirectory && destination == folder) {
      return proposal;
    }
    if (sourceMeta == null || !_existing.contains(sourceMeta.toLowerCase())) {
      if (createMetadata) proposal.metadata = create(targetMeta);
      if (targetMeta != null &&
          targetMeta != sourceMeta &&
          _existing.contains(targetMeta.toLowerCase())) {
        proposal.moveConflicts.add(targetMeta);
      }
    }
    if (smart && proposal.moves.isEmpty && proposal.moveConflicts.isEmpty) {
      proposal.originalMetadata = proposal.metadata;
    }
    return proposal;
  }
}
