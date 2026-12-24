import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/translations.dart';

String lastReadingText(History history, ComicChapters? chapters) {
  final prefix = '${"Last Reading".tl}: ';
  final page = 'P${history.page > 0 ? history.page : 1}';
  final fallback = '$prefix$page';
  if (chapters == null) return fallback;
  if (chapters.isPending) {
    final title = history.chapterTitle ?? 'E${history.ep}';
    return '$prefix$title - $page';
  }

  var ep = history.ep;
  if (ep < 1) return fallback;
  String progress(int total) => 'Chapter @ep'.tlParams({'ep': '$ep/$total'});
  final group = history.group;
  if (!chapters.isGrouped) {
    if (group != null || ep > chapters.length) return fallback;
    return '$prefix${progress(chapters.length)} - ${chapters.titles.elementAt(ep - 1)} - $page';
  }

  // 有组号时只在指定组内定位。旧记录的全局章号按目录顺序扣减，保留重复 ID。
  for (final (index, name) in chapters.groups.indexed) {
    if (group != null && group != index + 1) continue;
    final entries = chapters.getGroup(name);
    if (ep <= entries.length) {
      final title = entries.values.elementAt(ep - 1);
      return '$prefix$name - ${progress(entries.length)} - $title - $page';
    }
    if (group != null) return fallback;
    ep -= entries.length;
  }
  return fallback;
}
