import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';

bool get readComicOnTap => appdata.settings['directOpenComic'] == true;

enum FavoriteOpenAction {
  followDefault,
  details,
  read;

  static FavoriteOpenAction get current {
    // 旧版的 viewDetail 仍会受全局直读影响，且会将任何其他字符串视为直读。
    // 独立记录明确的详情选择，让旧版始终只收到能识别的两个值。
    return switch (appdata.settings['onClickFavorite']) {
      'read' => read,
      'viewDetail' when appdata.settings['favoriteOpenDetails'] == true =>
        details,
      _ => followDefault,
    };
  }

  void save() {
    appdata.settings['onClickFavorite'] = this == read ? 'read' : 'viewDetail';
    appdata.settings['favoriteOpenDetails'] = this == details;
    appdata.saveData();
  }

  bool shouldRead(ComicType type) {
    if (type == ComicType.local || this == followDefault) return readComicOnTap;
    return this == read;
  }
}
