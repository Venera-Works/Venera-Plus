import 'package:venera_plus/features/comic_storage/comic_storage.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

enum OrganizationMode { metadata, rename, full }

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
  final String edition;
  final List<RemoteEntry> companions;
  ComicVolumeName number;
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
  OrganizationChange? metadata;
  OrganizationChange? originalMetadata;
  String? destinationDirectory;
  bool duplicate = false;

  OrganizationChange? get selectedMetadata =>
      work.move ? metadata : originalMetadata;

  Iterable<OrganizationChange> get selected sync* {
    if (conflicts.isNotEmpty) return;
    if (work.move) yield* moves;
    if (work.create && selectedMetadata != null) yield selectedMetadata!;
  }
}
