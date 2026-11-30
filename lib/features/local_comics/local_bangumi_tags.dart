import 'package:flutter/material.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/features/bangumi/bangumi.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';

import 'local.dart';
import 'local_comic_metadata.dart';

Future<void> showLocalBangumiTagMatch(
  BuildContext context,
  LocalComic comic,
) async {
  final connectionIsCurrent = BangumiService().captureConnection();
  final subject = await showPopUpWidget<BangumiSubject?>(
    context,
    BangumiProgressPanel(
      sourceKey: comic.sourceKey,
      comicId: comic.id,
      comicTitle: comic.title,
      chapters: comic.chapters,
      history: null,
      selectMetadataOnly: true,
    ),
  );
  if (subject == null || !context.mounted) return;
  try {
    if (!connectionIsCurrent()) {
      throw StateError('Bangumi account has changed'.tl);
    }
    await LocalComicMetadata.applySubject(comic, subject);
    if (context.mounted) {
      context.showMessage(message: 'Local metadata updated'.tl);
    }
  } catch (error) {
    if (context.mounted) context.showMessage(message: '$error');
  }
}

Future<void> showLocalBangumiProgress(
  BuildContext context,
  LocalComic comic, {
  History? history,
}) {
  final connectionIsCurrent = BangumiService().captureConnection();
  return showSideBar(
    context,
    BangumiProgressPanel(
      sourceKey: comic.sourceKey,
      comicId: comic.id,
      comicTitle: comic.title,
      chapters: comic.chapters,
      history: history,
      initialSubjectId: comic.bangumiSubjectId,
      bindSubject: (subject, mode, reliableLocalProgress) {
        if (!connectionIsCurrent()) {
          throw StateError('Bangumi account has changed'.tl);
        }
        return LocalComicMetadata.bindSubject(
          comic,
          subject,
          mode,
          reliableLocalProgress,
        );
      },
    ),
  );
}
