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

typedef OrganizationSuggestion = ({
  String title,
  String author,
  bool review,
  String serial,
});

/// 仅保存已通过本地校验的建议。后续的人工编辑和归组不改写原始对照。
class OrganizationRecognition {
  OrganizationRecognition(OrganizationWork work, this.ai)
    : id = work.id,
      localTitle = work.title,
      localSerial = work.volumes.length == 1 ? work.volumes.single.serial : '',
      fileName = work.volumes.length == 1 ? work.volumes.single.file.name : '';

  final String id;
  final String localTitle;
  final String localSerial;
  final String fileName;
  final OrganizationSuggestion ai;

  bool get changed =>
      ai.title.isNotEmpty && ai.title != localTitle ||
      ai.author.isNotEmpty ||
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
  bool move = false;
  bool create = false;
  OrganizationRecognition? _imageRecognition;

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
  String? destinationDirectory;
  bool duplicate = false;

  OrganizationChange? get selectedMetadata =>
      work.move ? metadata : originalMetadata;

  Iterable<OrganizationChange> get selected sync* {
    if (conflicts.isNotEmpty || work.move && moveConflicts.isNotEmpty) return;
    if (work.move) yield* moves;
    if (work.create && selectedMetadata != null) yield selectedMetadata!;
  }
}
