import 'dart:convert';

import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

const organizationMaxDirectories = 2000;
const organizationMaxEntries = 100000;
const organizationMaxDepth = 10;

/// 扫描范围已校验为互不重叠的目录。仅按完整的目录边界向上查找。
String? organizationRootForDirectory(String directory, Set<String> roots) {
  while (directory.isNotEmpty) {
    if (roots.contains(directory)) return directory;
    if (directory == '/') break;
    final slash = directory.lastIndexOf('/', directory.length - 2);
    directory = directory.substring(0, slash + 1);
  }
  return null;
}

/// 库外目录只在本次操作中借用扫描器，不注册漫画源、不建立索引。
/// 同一账号的不同目录共用整理记录，实际范围取每次记录的 roots。
class OrganizationFolder extends RemoteLibrary {
  OrganizationFolder({
    required super.accountId,
    required super.name,
    required String directory,
  }) : super(
         id: 'organization-folder-$accountId',
         sourceKey: 'organization_folder_$accountId',
         directories: [directory],
         autoRefresh: false,
       );

  // 扫描器把库根当作分类。只借用父路径计算作品标识，读取和写入仍限于用户选择的目录。
  String get anchor {
    final path = directories.single;
    return path == '/'
        ? '/'
        : path.substring(0, path.lastIndexOf('/', path.length - 2) + 1);
  }
}

enum OrganizationMode { metadata, rename, full }

enum OrganizationNaming { original, volume, number }

enum OrganizationAiScope { all, uncertain }

enum OrganizationBatchAction { retry, skip, local, stop }

enum OrganizationMetadataStatus { matched, noMatch, failed, kept, pending }

/// 智能归档的目标分类必须与书库模拟扫描出的实际归属完全一致。
typedef OrganizationExpectedWork = ({
  String title,
  String metadataPath,
  Map<String, String> editions,
});

typedef OrganizationSuggestion = ({
  String title,
  String author,
  bool review,
  String serial,
});

/// 仅保存已通过本地校验的建议。后续的人工编辑和归组不改写原始对照。
class OrganizationRecognition {
  OrganizationRecognition(
    OrganizationWork work,
    this.ai, {
    OrganizationVolume? volume,
    this.unit = '',
    this.edition = '',
  }) : id = volume?.file.path ?? work.id,
       localTitle = work.title,
       localSerial =
           volume?.serial ??
           (work.volumes.length == 1 ? work.volumes.single.serial : ''),
       localUnit = volume?.number.unit ?? '',
       fileName =
           volume?.file.name ??
           (work.volumes.length == 1 ? work.volumes.single.file.name : '');

  final String id;
  final String localTitle;
  final String localSerial;
  final String localUnit;
  final String fileName;
  final String unit;
  final String edition;
  final OrganizationSuggestion ai;

  bool get changed =>
      ai.title.isNotEmpty && ai.title != localTitle ||
      ai.author.isNotEmpty ||
      unit.isNotEmpty && unit != localUnit ||
      ai.serial.isNotEmpty && int.parse(ai.serial) != int.tryParse(localSerial);
}

/// 仅允许两类文件操作。目录由执行器按需创建，已有文件禁止覆盖。
class OrganizationChange {
  const OrganizationChange({
    required this.groupId,
    required this.destination,
    this.source,
    this.content,
  }) : assert((source == null) != (content == null));

  final String groupId;
  final RemoteEntry? source;
  final String destination;
  final String? content;

  bool get isMetadataBackup {
    final file = source;
    if (file == null || destination != '${file.path}.bak') return false;
    final name = file.name.toLowerCase();
    return name == 'metadata.json' || name.endsWith('.metadata.json');
  }
}

/// 归档和同名附属文件是不可拆开的移动单元。
class OrganizationVolume {
  OrganizationVolume(this.file, this.edition, this.companions, this.number);

  final RemoteEntry file;
  String edition;
  final List<RemoteEntry> companions;
  ComicVolumeName number;
  String? correctedSerial;
  OrganizationRecognition? _recognition;

  String get serial {
    final first = number.first;
    if (first == null) return '';
    if (number.fraction.isNotEmpty) return '$first.${number.fraction}';
    if (number.last != null && number.last != first) {
      return '$first–${number.last}';
    }
    return correctedSerial ?? first.toString();
  }

  bool get canEditSerial =>
      !number.special &&
      number.fraction.isEmpty &&
      number.first == number.last &&
      !RegExp(r'番外|特[别別]篇').hasMatch(file.name);
}

class OrganizationWork {
  OrganizationWork({
    required this.id,
    required this.root,
    required this.directory,
    required this.title,
    required this.volumes,
    this.directoryWork = false,
    this.uncertainDirectory = false,
    this.family,
    this.shared = const [],
    this.images = const [],
    this.review = false,
  });

  final String id;
  final String root;
  final String directory;
  final bool directoryWork;
  final bool uncertainDirectory;
  final String? family;
  final List<OrganizationVolume> volumes;
  final List<RemoteEntry> images;
  final List<RemoteEntry> shared;
  String title;
  String author = '';
  bool review;
  bool suggested = false;
  bool regrouped = false;
  bool smartLayout = false;
  ComicMetaData? metadata;
  bool requireMatchedMetadata = false;
  OrganizationMetadataStatus? metadataStatus;
  RemoteEntry? metadataSource;
  bool move = false;
  bool create = false;
  OrganizationRecognition? _imageRecognition;

  void recordVolumeSuggestion(
    OrganizationVolume volume,
    OrganizationSuggestion suggestion, {
    String unit = '',
    String edition = '',
  }) {
    volume._recognition = OrganizationRecognition(
      this,
      suggestion,
      volume: volume,
      unit: unit,
      edition: edition,
    );
    review = true;
  }

  // 同一原作品的各卷共享一份依据。拆分、合并时只展示随卷带来的建议。
  void recordSuggestion(OrganizationSuggestion suggestion) {
    final recognition = OrganizationRecognition(this, suggestion);
    if (volumes.isEmpty) _imageRecognition = recognition;
    for (final volume in volumes) {
      volume._recognition = recognition;
    }
    suggested = true;
    review |= suggestion.review || recognition.changed;
  }

  bool get analyzedByAi =>
      _imageRecognition != null ||
      volumes.any((volume) => volume._recognition != null);

  Iterable<OrganizationRecognition> get recognitions {
    if (!analyzedByAi) return const [];
    return {
      ?_imageRecognition,
      for (final volume in volumes) ?volume._recognition,
    };
  }

  bool get canRegroup =>
      volumes.isNotEmpty &&
      shared.isEmpty &&
      !directoryWork &&
      volumes.every((volume) => volume.edition.isEmpty);

  Iterable<RemoteEntry> get files sync* {
    for (final volume in volumes) {
      yield volume.file;
      yield* volume.companions;
    }
    yield* images;
    yield* shared;
  }
}

class OrganizationProposal {
  OrganizationProposal(this.work);
  final OrganizationWork work;
  final moves = <OrganizationChange>[];
  final conflicts = <String>{};
  final moveConflicts = <String>{};
  final missingNumbers = <String>[];
  final duplicateNumbers = <String>[];
  OrganizationChange? metadata;
  OrganizationChange? originalMetadata;
  String? sourceMetadataPath;
  String? targetMetadataPath;
  String? destinationDirectory;
  bool duplicate = false;

  OrganizationChange? get selectedMetadata =>
      work.move ? metadata : originalMetadata;

  void applyMetadataBackup() {
    final source = work.metadataSource;
    final data = work.metadata;
    if (source == null || data == null) return;
    // 只有原位、或原资料确实随书移到的路径，才能被此次补全接管。
    final destination = moves
        .where((move) => move.source == source)
        .firstOrNull
        ?.destination;
    final content = jsonEncode(data.toJson());
    originalMetadata = OrganizationChange(
      groupId: work.id,
      destination: source.path,
      content: content,
    );
    metadata = destination != null
        ? OrganizationChange(
            groupId: work.id,
            destination: destination,
            content: content,
          )
        : targetMetadataPath == source.path
        ? originalMetadata
        : null;
  }

  OrganizationExpectedWork? get expectedWork {
    if (!work.smartLayout || !work.move || work.volumes.length < 2) return null;
    final targets = {
      for (final change in moves) change.source!.path: change.destination,
    };
    return (
      title: work.title,
      metadataPath: '${destinationDirectory!}metadata.json',
      editions: {
        for (final v in work.volumes)
          targets[v.file.path] ?? v.file.path: v.edition,
      },
    );
  }

  /// 只有本次勾选了补全才替换原来的随迁操作，其他情况下元数据仍随书移动。
  Iterable<OrganizationChange> get selectedMoves sync* {
    final backup = work.create && selectedMetadata != null
        ? work.metadataSource
        : null;
    if (work.move) {
      for (final change in moves) {
        if (change.source != backup) yield change;
      }
    }
    if (backup != null) {
      yield OrganizationChange(
        groupId: work.id,
        source: backup,
        destination: '${backup.path}.bak',
      );
    }
  }

  Iterable<OrganizationChange> get selected sync* {
    if (conflicts.isNotEmpty || work.move && moveConflicts.isNotEmpty) return;
    yield* selectedMoves;
    if (work.create && selectedMetadata != null) yield selectedMetadata!;
  }
}
