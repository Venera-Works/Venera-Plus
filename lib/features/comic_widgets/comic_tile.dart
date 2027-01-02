import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/message.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/image_provider/cover_image_cache.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/foundation/keyword_settings_store.dart';

import 'rating.dart';

typedef ComicPageBuilder =
    Widget Function({
      required String id,
      required String sourceKey,
      String? cover,
      String? title,
      int? heroID,
    });

typedef AddComicFavoriteHandler = void Function(List<Comic> comics);
typedef ComicTileStateResolver = ComicTileState Function(Comic comic);
typedef ComicTileIdentityResolver = Object Function(Comic comic);
typedef ComicDetailsHandler =
    void Function(BuildContext context, Comic comic, int? heroID);
typedef ComicTileImageProviderResolver = ImageProvider? Function(Comic comic);
typedef ComicWidgetListenerRegistrar = void Function(VoidCallback listener);
typedef ComicFavoriteDisplayStateResolver =
    ComicFavoriteDisplayState Function();

class ComicTileState {
  const ComicTileState({
    this.isFavorite = false,
    this.historyPage,
    this.historyMaxPage,
    this.historyDescription,
    this.historyTooltip,
    this.hasNewUpdate = false,
  });

  final bool isFavorite;
  final int? historyPage;
  final int? historyMaxPage;
  final String? historyDescription;
  final String? historyTooltip;
  final bool hasNewUpdate;
}

class ComicFavoriteDisplayState {
  const ComicFavoriteDisplayState({
    this.isGallery = false,
    this.galleryColumns,
  });

  final bool isGallery;
  final int? galleryColumns;
}

ComicPageBuilder? _comicPageBuilder;
ComicDetailsHandler? _comicDetailsHandler;
ComicDetailsHandler? _comicEntryHandler;
ComicDetailsHandler? _comicReadHandler;
ComicTileIdentityResolver? _comicTileIdentityResolver;

Object comicWidgetIdentity(Comic comic) =>
    _comicTileIdentityResolver?.call(comic) ?? (comic.sourceKey, comic.id);

AddComicFavoriteHandler? _addComicFavoriteHandler;
ComicTileStateResolver? _comicTileStateResolver;
ComicTileImageProviderResolver? _comicTileImageProviderResolver;
Listenable? _comicTileCoverChanges;
ComicWidgetListenerRegistrar? _addComicWidgetStateListener;
ComicWidgetListenerRegistrar? _removeComicWidgetStateListener;
ComicFavoriteDisplayStateResolver? _comicFavoriteDisplayStateResolver;

void configureComicWidgets({
  ComicPageBuilder? comicPageBuilder,
  ComicDetailsHandler? openDetails,
  ComicDetailsHandler? openEntry,
  ComicDetailsHandler? openRead,
  ComicTileIdentityResolver? identityResolver,
  AddComicFavoriteHandler? addFavorite,
  ComicTileStateResolver? tileStateResolver,
  ComicTileImageProviderResolver? tileImageProviderResolver,
  Listenable? coverChanges,
  ComicWidgetListenerRegistrar? addStateListener,
  ComicWidgetListenerRegistrar? removeStateListener,
  ComicFavoriteDisplayStateResolver? favoriteDisplayStateResolver,
}) {
  _comicPageBuilder = comicPageBuilder;
  _comicDetailsHandler = openDetails;
  _comicEntryHandler = openEntry;
  _comicReadHandler = openRead;
  _comicTileIdentityResolver = identityResolver;
  _addComicFavoriteHandler = addFavorite;
  _comicTileStateResolver = tileStateResolver;
  _comicTileImageProviderResolver = tileImageProviderResolver;
  _comicTileCoverChanges = coverChanges;
  _addComicWidgetStateListener = addStateListener;
  _removeComicWidgetStateListener = removeStateListener;
  _comicFavoriteDisplayStateResolver = favoriteDisplayStateResolver;
}

void addComicWidgetStateListener(VoidCallback listener) {
  _addComicWidgetStateListener?.call(listener);
}

void removeComicWidgetStateListener(VoidCallback listener) {
  _removeComicWidgetStateListener?.call(listener);
}

ComicFavoriteDisplayState comicFavoriteDisplayState() {
  return _comicFavoriteDisplayStateResolver?.call() ??
      const ComicFavoriteDisplayState();
}

Widget _buildComicPage({
  required String id,
  required String sourceKey,
  String? cover,
  String? title,
  int? heroID,
}) {
  final builder =
      _comicPageBuilder ??
      (throw StateError("Comic page builder is not configured."));
  return builder(
    id: id,
    sourceKey: sourceKey,
    cover: cover,
    title: title,
    heroID: heroID,
  );
}

void _openComicEntry(BuildContext context, Comic comic, int? heroID) {
  final handler = _comicEntryHandler;
  if (handler != null) {
    handler(context, comic, heroID);
  } else {
    _openComicPage(context: context, comic: comic, heroID: heroID);
  }
}

void _openComicPage({
  BuildContext? context,
  required Comic comic,
  int? heroID,
}) {
  final targetContext = context ?? App.mainNavigatorKey?.currentContext;
  if (targetContext == null) return;
  final handler = _comicDetailsHandler;
  if (handler != null) {
    handler(targetContext, comic, heroID);
    return;
  }
  targetContext.to(
    () => _buildComicPage(
      id: comic.id,
      sourceKey: comic.sourceKey,
      cover: comic.cover,
      title: comic.title,
      heroID: heroID,
    ),
  );
}

void _addComicToFavorites(List<Comic> comics) {
  final handler =
      _addComicFavoriteHandler ??
      (throw StateError("Add comic favorite handler is not configured."));
  handler(comics);
}

ImageProvider? comicTileImageProvider(Comic comic) {
  return _comicTileImageProviderResolver?.call(comic);
}

Widget _buildComicTileImage(
  BuildContext context,
  Comic comic, {
  bool gaplessPlayback = false,
}) {
  Widget buildCover(BuildContext context, Widget? _) {
    final image = comicTileImageProvider(comic);
    if (image == null) return const SizedBox();
    return AnimatedImage(
      image: image,
      cacheWidth: comicCoverCacheWidth(MediaQuery.devicePixelRatioOf(context)),
      fit: BoxFit.cover,
      width: double.infinity,
      height: double.infinity,
      gaplessPlayback: gaplessPlayback,
    );
  }

  final changes = _comicTileCoverChanges;
  return changes == null
      ? buildCover(context, null)
      : ListenableBuilder(listenable: changes, builder: buildCover);
}

ComicTileState _tileState(Comic comic) {
  return _comicTileStateResolver?.call(comic) ?? const ComicTileState();
}

BoxDecoration modernComicCoverDecoration(BuildContext context) {
  final shadow = Theme.of(context).shadowColor;
  return BoxDecoration(
    color: context.colorScheme.surfaceContainer,
    borderRadius: BorderRadius.circular(context.modernTheme!.coverRadius),
    boxShadow: [
      BoxShadow(
        color: shadow.withValues(
          alpha: shadow.a * (context.isDarkMode ? 0.22 : 0.10),
        ),
        blurRadius: 6,
        offset: const Offset(0, 2),
      ),
    ],
  );
}

Widget _buildUpdateBadge(BuildContext context, {double size = 24}) {
  if (context.modernTheme != null) {
    return Container(
      height: size,
      width: size,
      decoration: BoxDecoration(
        color: context.colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Icon(
        Icons.update,
        size: size * 0.72,
        color: context.colorScheme.onErrorContainer,
      ),
    );
  }
  return Container(
    height: size,
    width: size,
    color: Colors.deepOrange.shade700,
    child: Icon(Icons.update, size: size * 2 / 3, color: Colors.white),
  );
}

enum ComicTileDisplayMode { detailed, gallery }

class ComicTile extends StatelessWidget {
  const ComicTile({
    super.key,
    required this.comic,
    this.enableLongPressed = true,
    this.badge,
    this.menuOptions,
    this.onTap,
    this.onLongPressed,
    this.onBlocked,
    this.heroID,
    this.displayMode,
    this.galleryProgress,
    this.hideFavoriteBadge = false,
  });

  final Comic comic;

  final bool enableLongPressed;

  final String? badge;

  final List<MenuEntry>? menuOptions;

  final VoidCallback? onTap;

  final VoidCallback? onLongPressed;

  final VoidCallback? onBlocked;

  final int? heroID;

  final ComicTileDisplayMode? displayMode;

  final String? galleryProgress;

  final bool hideFavoriteBadge;

  void _onTap(BuildContext context) {
    if (onTap != null) {
      onTap!();
      return;
    }
    _openComicEntry(context, comic, heroID);
  }

  void _openDetails([BuildContext? context]) {
    _openComicPage(context: context, comic: comic, heroID: heroID);
  }

  void _onLongPressed(BuildContext context) {
    if (onLongPressed != null) {
      onLongPressed!();
      return;
    }
    onLongPress(context);
  }

  void onLongPress(BuildContext context) {
    final renderBox = context.findRenderObject() as RenderBox;
    final location = renderBox.localToGlobal(
      renderBox.size.center(Offset.zero),
    );
    showMenu(location, context, centerHorizontally: true);
  }

  void onSecondaryTap(TapDownDetails details, BuildContext context) {
    showMenu(details.globalPosition, context);
  }

  void showMenu(
    Offset location,
    BuildContext context, {
    bool centerHorizontally = false,
  }) {
    final read = _comicReadHandler;
    final entries = [
      MenuEntry(
        icon: Icons.chrome_reader_mode_outlined,
        text: 'Details'.tl,
        onClick: () => _openDetails(context),
      ),
      if (onTap == null && !readComicOnTap && read != null)
        MenuEntry(
          icon: Icons.menu_book_outlined,
          text: 'Read'.tl,
          onClick: () => read(context, comic, heroID),
        ),
      MenuEntry(
        icon: Icons.copy,
        text: 'Copy Title'.tl,
        onClick: () {
          Clipboard.setData(ClipboardData(text: comic.title));
          App.rootContext.showMessage(message: 'Title copied'.tl);
        },
      ),
      MenuEntry(
        icon: Icons.stars_outlined,
        text: 'Add to favorites'.tl,
        onClick: () {
          _addComicToFavorites([comic]);
        },
      ),
      MenuEntry(
        icon: Icons.block,
        text: 'Block'.tl,
        onClick: () => block(context),
      ),
      ...?menuOptions,
    ];
    showMenuX(
      App.rootContext,
      location,
      entries,
      centerHorizontally: centerHorizontally,
    );
  }

  @override
  Widget build(BuildContext context) {
    final type = switch (displayMode) {
      ComicTileDisplayMode.detailed => 'detailed',
      ComicTileDisplayMode.gallery => 'gallery',
      null => appdata.settings['comicDisplayMode'],
    };

    final state = _tileState(comic);
    final child = switch (type) {
      'detailed' => _buildDetailedMode(context, state),
      'gallery' => _buildGalleryMode(context, state),
      _ => _buildBriefMode(context, state),
    };
    if (context.modernTheme != null) {
      return ModernPress(liftOnHover: true, child: child);
    }

    final isFavorite = state.isFavorite && !hideFavoriteBadge;
    final historyPage = galleryProgress != null
        ? null
        : state.historyPage == 0
        ? 1
        : state.historyPage;
    final hasUpdate = state.hasNewUpdate;

    if (!isFavorite && historyPage == null && !hasUpdate) {
      return child;
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final isGallery = type == 'gallery';
        final compact = isGallery && constraints.maxWidth < 88;
        final galleryPadding = isGallery ? _galleryPadding(compact) : null;
        final badgeSize = compact ? 18.0 : 24.0;
        final detailedProgress = historyPage == null
            ? null
            : state.historyDescription;
        return Stack(
          children: [
            Positioned.fill(child: child),
            Positioned(
              left: galleryPadding?.left ?? (type == 'detailed' ? 16 : 6),
              top: galleryPadding?.top ?? 8,
              child: Container(
                height: detailedProgress == null ? badgeSize : null,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(4),
                ),
                clipBehavior: Clip.antiAlias,
                child: Row(
                  children: [
                    if (isFavorite)
                      Container(
                        height: badgeSize,
                        width: badgeSize,
                        color: Colors.green,
                        child: Icon(
                          Icons.bookmark_rounded,
                          size: badgeSize * 2 / 3,
                          color: Colors.white,
                        ),
                      ),
                    if (historyPage != null && detailedProgress != null)
                      Tooltip(
                        message: state.historyTooltip ?? detailedProgress,
                        child: Semantics(
                          label: state.historyTooltip ?? detailedProgress,
                          excludeSemantics: true,
                          child: Container(
                            constraints: BoxConstraints(
                              maxWidth: math.max(
                                1,
                                constraints.maxWidth -
                                    32 -
                                    (isFavorite ? badgeSize : 0) -
                                    (hasUpdate ? badgeSize : 0),
                              ),
                            ),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 4,
                              vertical: 3,
                            ),
                            color: context.colorScheme.primaryContainer,
                            child: Text(
                              detailedProgress,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: compact ? 10 : 12,
                                color: context.colorScheme.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ),
                      ),
                    if (historyPage != null && detailedProgress == null)
                      Container(
                        height: badgeSize,
                        color: Colors.blue.toOpacity(0.9),
                        constraints: BoxConstraints(minWidth: badgeSize),
                        padding: EdgeInsets.symmetric(
                          horizontal: compact ? 2 : 4,
                        ),
                        child: CustomPaint(
                          painter: _ReadingHistoryPainter(
                            historyPage,
                            state.historyMaxPage,
                          ),
                        ),
                      ),
                    if (hasUpdate) _buildUpdateBadge(context, size: badgeSize),
                  ],
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget buildImage(BuildContext context) =>
      _buildComicTileImage(context, comic);

  Widget _modernCover(
    BuildContext context,
    Widget image,
    ComicTileState state, {
    Widget? caption,
  }) {
    final favorite = state.isFavorite && !hideFavoriteBadge;
    final page = galleryProgress != null
        ? null
        : state.historyPage == 0
        ? 1
        : state.historyPage;
    if (!favorite && !state.hasNewUpdate && page == null && caption == null) {
      return image;
    }

    // 将角标限制在实际封面内，避免小尺寸卡片上的进度和说明互相遮挡。
    return Stack(
      fit: StackFit.expand,
      children: [
        image,
        Padding(
          padding: const EdgeInsets.all(4),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final width = constraints.maxWidth;
              final compact = width < 80;
              final size = math.min(
                compact ? 17.0 : 21.0,
                math.min(width / 2, constraints.maxHeight * 0.3),
              );
              return Column(
                children: [
                  if (favorite || state.hasNewUpdate)
                    Row(
                      children: [
                        if (favorite)
                          Container(
                            height: size,
                            width: size,
                            decoration: BoxDecoration(
                              color: context.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(6),
                            ),
                            child: Icon(
                              Icons.bookmark_rounded,
                              size: size * 0.72,
                              color: context.colorScheme.onPrimaryContainer,
                            ),
                          ),
                        const Spacer(),
                        if (state.hasNewUpdate)
                          _buildUpdateBadge(context, size: size),
                      ],
                    ),
                  if (caption != null || page != null)
                    Expanded(
                      child: FittedBox(
                        alignment: Alignment.bottomCenter,
                        fit: BoxFit.scaleDown,
                        child: SizedBox(
                          width: width,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              ?caption,
                              if (page != null)
                                Align(
                                  alignment: Alignment.bottomLeft,
                                  child: _progressBadge(state, page, compact),
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _progressBadge(ComicTileState state, int page, bool compact) {
    final total = state.historyMaxPage;
    final progress =
        state.historyDescription ?? (total == null ? '$page' : '$page/$total');
    final completed = state.historyDescription == null && page == total;
    final label = state.historyTooltip ?? progress;
    return Tooltip(
      message: label,
      child: Semantics(
        label: label,
        excludeSemantics: true,
        child: Container(
          padding: EdgeInsets.symmetric(
            horizontal: compact ? 3 : 5,
            vertical: 3,
          ),
          decoration: BoxDecoration(
            color: const Color(0xDA171717),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!compact && !completed) ...[
                const Icon(Icons.history, color: Colors.white, size: 13),
                const SizedBox(width: 3),
              ],
              Flexible(
                child: Text(
                  completed ? '✓' : progress,
                  maxLines: state.historyDescription == null ? 1 : 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: compact ? 10 : 11,
                    height: 1.2,
                    fontWeight: FontWeight.w600,
                    color: Colors.white,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildDetailedMode(BuildContext context, ComicTileState state) {
    return LayoutBuilder(
      builder: (context, constrains) {
        final modern = context.modernTheme;
        final compact = modern != null && constrains.maxHeight < 116;
        final height =
            constrains.maxHeight - (modern == null || compact ? 16 : 28);
        final width = modern == null
            ? height * 0.68
            : math.min(height * 0.68, constrains.maxWidth * 0.36);

        Widget image = Container(
          width: width,
          height: double.infinity,
          decoration: modern != null
              ? modernComicCoverDecoration(context)
              : BoxDecoration(
                  color: Theme.of(context).colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: context.colorScheme.outlineVariant,
                      blurRadius: 1,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
          clipBehavior: Clip.antiAlias,
          child: buildImage(context),
        );

        if (heroID != null) {
          image = Hero(tag: "cover$heroID", child: image);
        }

        if (modern != null) {
          image = SizedBox(
            width: width,
            child: _modernCover(context, image, state),
          );
        }

        final radius = BorderRadius.circular(modern?.panelRadius ?? 12);
        final tile = ClickInkWell(
          borderRadius: radius,
          onTap: () => _onTap(context),
          onLongPress: enableLongPressed ? () => _onLongPressed(context) : null,
          onSecondaryTapDown: (detail) => onSecondaryTap(detail, context),
          child: Padding(
            padding: modern == null
                ? const EdgeInsets.fromLTRB(16, 8, 24, 8)
                : EdgeInsets.symmetric(
                    horizontal: compact ? 6 : 10,
                    vertical: compact ? 4 : 9,
                  ),
            child: Row(
              children: [
                image,
                SizedBox(
                  width: modern == null
                      ? 16
                      : compact
                      ? 8
                      : 12,
                  height: 5,
                ),
                Expanded(
                  child: _ComicDescription(
                    title: comic.maxPage == null
                        ? comic.title.replaceAll("\n", "")
                        : "[${comic.maxPage}P]${comic.title.replaceAll("\n", "")}",
                    subtitle: comic.subtitle ?? '',
                    description: comic.description,
                    badge: badge ?? comic.language,
                    tags: comic.tags,
                    maxLines: compact ? 1 : 2,
                    enableTranslate:
                        ComicSource.find(
                          comic.sourceKey,
                        )?.enableTagsTranslate ??
                        false,
                    rating: comic.stars,
                  ),
                ),
              ],
            ),
          ),
        );
        if (modern == null) return tile;
        return Padding(
          padding: EdgeInsets.symmetric(
            horizontal: 8,
            vertical: compact ? 4 : 5,
          ),
          child: Material(
            color: context.colorScheme.surfaceContainerLow,
            borderRadius: radius,
            child: tile,
          ),
        );
      },
    );
  }

  Widget _buildBriefMode(BuildContext context, ComicTileState state) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final modern = context.modernTheme;
        Widget image = Container(
          decoration: modern != null
              ? modernComicCoverDecoration(context)
              : BoxDecoration(
                  color: context.colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.toOpacity(0.2),
                      blurRadius: 2,
                      offset: const Offset(0, 2),
                    ),
                  ],
                ),
          clipBehavior: Clip.antiAlias,
          child: buildImage(context),
        );

        if (heroID != null) {
          image = Hero(tag: "cover$heroID", child: image);
        }

        Widget? buildCaption() {
          final subtitle = comic.subtitle?.replaceAll('\n', '').trim();
          final text = comic.description.isNotEmpty
              ? comic.description.split('|').join('\n')
              : (subtitle?.isNotEmpty == true ? subtitle : null);
          final fortSize = constraints.maxWidth < 80
              ? 8.0
              : constraints.maxWidth < 150
              ? 10.0
              : 12.0;

          if (text == null) return null;

          var children = <Widget>[];
          var lines = text.split('\n');
          lines.removeWhere((e) => e.trim().isEmpty);
          if (lines.length > 3) {
            lines = lines.sublist(0, 3);
          }
          for (var line in lines) {
            children.add(
              Container(
                margin: const EdgeInsets.fromLTRB(2, 0, 2, 2),
                padding: constraints.maxWidth < 80
                    ? const EdgeInsets.fromLTRB(3, 1, 3, 1)
                    : constraints.maxWidth < 150
                    ? const EdgeInsets.fromLTRB(4, 2, 4, 2)
                    : const EdgeInsets.fromLTRB(5, 2, 5, 2),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(modern == null ? 8 : 6),
                  color: Colors.black.toOpacity(modern == null ? 0.5 : 0.70),
                ),
                constraints: BoxConstraints(maxWidth: constraints.maxWidth),
                child: Text(
                  line,
                  style: TextStyle(
                    fontWeight: FontWeight.w500,
                    fontSize: fortSize,
                    color: Colors.white,
                  ),
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.end,
            children: children,
          );
        }

        final caption = buildCaption();
        return ClickInkWell(
          borderRadius: BorderRadius.circular(modern?.coverRadius ?? 8),
          onTap: () => _onTap(context),
          onLongPress: enableLongPressed ? () => _onLongPressed(context) : null,
          onSecondaryTapDown: (detail) => onSecondaryTap(detail, context),
          child: Column(
            children: [
              Expanded(
                child: modern == null
                    ? Stack(
                        children: [
                          Positioned.fill(child: image),
                          Align(
                            alignment: Alignment.bottomRight,
                            child: caption ?? const SizedBox(),
                          ),
                        ],
                      )
                    : _modernCover(context, image, state, caption: caption),
              ),
              Padding(
                padding: modern == null
                    ? const EdgeInsets.fromLTRB(4, 4, 4, 0)
                    : const EdgeInsets.fromLTRB(1, 6, 1, 0),
                child: Text(
                  comic.title.replaceAll('\n', ''),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: modern == null
                      ? const TextStyle(fontWeight: FontWeight.w500)
                      : TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: constraints.maxWidth < 88 ? 11 : 14,
                          height: 1.3,
                        ),
                ),
              ),
            ],
          ).paddingHorizontal(6).paddingVertical(8),
        );
      },
    );
  }

  static EdgeInsets _galleryPadding(bool compact) => compact
      ? const EdgeInsets.fromLTRB(4, 5, 4, 4)
      : const EdgeInsets.fromLTRB(6, 8, 6, 6);

  Widget _buildGalleryMode(BuildContext context, ComicTileState state) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 88;
        final progress = galleryProgress;
        final titleSize = compact ? 10.0 : 13.0;
        final largeText =
            MediaQuery.textScalerOf(context).scale(titleSize) > 16;
        final modern = context.modernTheme;
        Widget image = Container(
          decoration: modern != null
              ? modernComicCoverDecoration(context)
              : BoxDecoration(
                  color: context.colorScheme.secondaryContainer,
                  borderRadius: BorderRadius.circular(8),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.toOpacity(0.16),
                      blurRadius: 2,
                      offset: const Offset(0, 1),
                    ),
                  ],
                ),
          clipBehavior: Clip.antiAlias,
          child: buildImage(context),
        );

        if (heroID != null) {
          image = Hero(tag: 'cover$heroID', child: image);
        }

        if (progress != null && progress.isNotEmpty) {
          image = Stack(
            fit: StackFit.expand,
            children: [
              image,
              Align(
                alignment: Alignment.bottomCenter,
                child: Tooltip(
                  message: progress,
                  child: Container(
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 3,
                      vertical: 2,
                    ),
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.vertical(
                        bottom: Radius.circular(modern?.coverRadius ?? 8),
                      ),
                    ),
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        compact
                            ? progress.split('\n').last
                            : progress.replaceAll('\n', ' · '),
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: compact ? 10 : 12,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          );
        }

        return ClickInkWell(
          borderRadius: BorderRadius.circular(modern?.coverRadius ?? 8),
          onTap: () => _onTap(context),
          onLongPress: enableLongPressed ? () => _onLongPressed(context) : null,
          onSecondaryTapDown: (detail) => onSecondaryTap(detail, context),
          child: Padding(
            padding: _galleryPadding(compact),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: modern == null
                      ? image
                      : _modernCover(context, image, state),
                ),
                SizedBox(height: compact ? 3 : 5),
                SizedBox(
                  height: modern == null
                      ? (compact ? 24 : 36)
                      : math.min(
                          compact ? 18.0 : 36.0,
                          constraints.maxHeight * 0.26,
                        ),
                  child: Text(
                    comic.title.replaceAll('\n', ''),
                    maxLines: compact || largeText ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: titleSize,
                      fontWeight: modern == null
                          ? FontWeight.w500
                          : FontWeight.w600,
                      height: modern == null ? null : 1.3,
                    ),
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  List<String> _splitText(String text) {
    // split text by comma, brackets
    var words = <String>[];
    var buffer = StringBuffer();
    var inBracket = false;
    String? prevBracket;
    for (var i = 0; i < text.length; i++) {
      var c = text[i];
      if (c == '[' || c == '(') {
        if (inBracket) {
          buffer.write(c);
        } else {
          if (buffer.isNotEmpty) {
            words.add(buffer.toString().trim());
            buffer.clear();
          }
          inBracket = true;
          prevBracket = c;
        }
      } else if (c == ']' || c == ')') {
        if (prevBracket == '[' && c == ']' || prevBracket == '(' && c == ')') {
          if (buffer.isNotEmpty) {
            words.add(buffer.toString().trim());
            buffer.clear();
          }
          inBracket = false;
        } else {
          buffer.write(c);
        }
      } else if (c == ',') {
        if (inBracket) {
          buffer.write(c);
        } else {
          words.add(buffer.toString().trim());
          buffer.clear();
        }
      } else {
        buffer.write(c);
      }
    }
    if (buffer.isNotEmpty) {
      words.add(buffer.toString().trim());
    }
    words.removeWhere((element) => element == "");
    words = words.toSet().toList();
    return words;
  }

  void block(BuildContext comicTileContext) {
    showDialog(
      context: App.rootContext,
      animationStyle: MediaQuery.disableAnimationsOf(comicTileContext)
          ? AnimationStyle.noAnimation
          : null,
      builder: (context) {
        var words = <String>[];
        var all = <String>[];
        bool saving = false;
        bool failed = false;
        all.addAll(_splitText(comic.title));
        if (comic.subtitle != null && comic.subtitle != "") {
          all.add(comic.subtitle!);
        }
        all.addAll(comic.tags ?? []);
        return StatefulBuilder(
          builder: (context, setState) {
            return ContentDialog(
              title: 'Block'.tl,
              content: ConstrainedBox(
                constraints: BoxConstraints(
                  maxHeight: math.min(400, context.height - 136),
                ),
                child: SingleChildScrollView(
                  child: Wrap(
                    runSpacing: 8,
                    spacing: 8,
                    children: [
                      if (failed) Text('Failed to save keyword rules'.tl),
                      for (var word in all.toSet())
                        OptionChip(
                          text: (comic.tags?.contains(word) ?? false)
                              ? word.translateTagIfNeed
                              : word,
                          isSelected: words.contains(word),
                          onTap: () {
                            if (saving || failed) return;
                            setState(() {
                              if (!words.contains(word)) {
                                words.add(word);
                              } else {
                                words.remove(word);
                              }
                            });
                          },
                        ),
                    ],
                  ),
                ).paddingHorizontal(16),
              ),
              actions: [
                Button.filled(
                  isLoading: saving,
                  onPressed: () async {
                    if (saving) return;
                    final selected = [
                      for (final word in words)
                        KeywordRule.suggested(
                          word,
                          tag: comic.tags?.contains(word) ?? false,
                        ),
                    ];
                    setState(() {
                      saving = true;
                    });
                    try {
                      if (failed) {
                        await keywordSettings.retry();
                      } else {
                        await keywordSettings.blockRules(
                          BlockedKeywordList.comics,
                          selected,
                        );
                      }
                      if (comicTileContext.mounted) onBlocked?.call();
                      if (context.mounted) {
                        context.pop();
                        App.rootContext.showMessage(message: 'Blocked'.tl);
                      }
                    } catch (_) {
                      if (context.mounted) {
                        setState(() {
                          failed = true;
                        });
                      }
                    } finally {
                      if (context.mounted) {
                        setState(() {
                          saving = false;
                        });
                      }
                    }
                  },
                  child: Text((failed ? 'Retry' : 'Block').tl),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _ComicDescription extends StatelessWidget {
  const _ComicDescription({
    required this.title,
    required this.subtitle,
    required this.description,
    required this.enableTranslate,
    this.badge,
    this.maxLines = 2,
    this.tags,
    this.rating,
  });

  final String title;
  final String subtitle;
  final String description;
  final String? badge;
  final List<String>? tags;
  final int maxLines;
  final bool enableTranslate;
  final double? rating;

  @override
  Widget build(BuildContext context) {
    if (tags != null) {
      tags!.removeWhere((element) => element.removeAllBlank == "");
      for (var s in tags!) {
        s = s.replaceAll("\n", " ");
      }
    }
    var enableTranslate =
        App.locale.languageCode == 'zh' && this.enableTranslate;
    final modern = context.modernTheme != null;
    final compact = modern && maxLines == 1;
    final hasTags = tags != null && tags!.isNotEmpty;
    final descriptionLines = compact
        ? 1
        : hasTags
        ? 2
        : 3;
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          title.trim(),
          style: modern
              ? TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: compact ? 14 : 16,
                  height: 1.25,
                )
              : const TextStyle(fontWeight: FontWeight.w500, fontSize: 14.0),
          maxLines: maxLines,
          overflow: TextOverflow.ellipsis,
          softWrap: true,
        ),
        if (subtitle != "")
          Text(
            subtitle,
            style: TextStyle(
              fontSize: modern ? 12 : 10.0,
              height: modern ? 1.3 : null,
              color: modern
                  ? context.colorScheme.onSurfaceVariant
                  : context.colorScheme.onSurface.toOpacity(0.7),
            ),
            maxLines: 1,
            softWrap: true,
            overflow: TextOverflow.ellipsis,
          ),
        const SizedBox(height: 4),
        if (hasTags)
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                if (constraints.maxHeight < 22) {
                  return Container();
                }
                int cnt = (constraints.maxHeight - 22).toInt() ~/ 25;
                return Container(
                  clipBehavior: Clip.antiAlias,
                  height: 21 + cnt * 24,
                  width: double.infinity,
                  decoration: const BoxDecoration(),
                  child: Wrap(
                    runAlignment: WrapAlignment.start,
                    clipBehavior: Clip.antiAlias,
                    crossAxisAlignment: WrapCrossAlignment.end,
                    spacing: 4,
                    runSpacing: 3,
                    children: [
                      for (var s in tags!)
                        Container(
                          height: 21,
                          padding: const EdgeInsets.symmetric(horizontal: 4),
                          constraints: BoxConstraints(
                            maxWidth: constraints.maxWidth * 0.45,
                          ),
                          decoration: BoxDecoration(
                            color: s == "Unavailable"
                                ? context.colorScheme.errorContainer
                                : modern
                                ? context.colorScheme.surfaceContainer
                                : context.colorScheme.secondaryContainer,
                            borderRadius: BorderRadius.circular(modern ? 6 : 8),
                          ),
                          child: Center(
                            widthFactor: 1,
                            child: Text(
                              enableTranslate
                                  ? TagsTranslation.translateTag(s)
                                  : s.split(':').last,
                              style: const TextStyle(fontSize: 12),
                              softWrap: true,
                              overflow: TextOverflow.ellipsis,
                              maxLines: 1,
                            ),
                          ),
                        ),
                    ],
                  ),
                ).toAlign(Alignment.topCenter);
              },
            ),
          )
        else
          const Spacer(),
        Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (rating != null)
                    modern
                        ? FittedBox(
                            fit: BoxFit.scaleDown,
                            child: StarRating(
                              value: rating!,
                              size: compact ? 14 : 18,
                            ),
                          )
                        : StarRating(value: rating!, size: 18),
                  Text(
                    description,
                    style: modern
                        ? TextStyle(
                            fontSize: 12,
                            height: 1.25,
                            color: context.colorScheme.onSurfaceVariant,
                          )
                        : const TextStyle(fontSize: 12.0),
                    maxLines: descriptionLines,
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            if (badge != null)
              Container(
                constraints: modern ? const BoxConstraints(maxWidth: 60) : null,
                padding: const EdgeInsets.fromLTRB(6, 4, 6, 4),
                decoration: BoxDecoration(
                  color: modern
                      ? context.colorScheme.surfaceContainer
                      : Theme.of(context).colorScheme.tertiaryContainer,
                  borderRadius: const BorderRadius.all(Radius.circular(8)),
                ),
                child: Center(
                  child: Text(
                    "${badge![0].toUpperCase()}${badge!.substring(1).toLowerCase()}",
                    style: const TextStyle(fontSize: 12),
                    maxLines: modern ? 1 : null,
                    overflow: modern ? TextOverflow.ellipsis : null,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
    if (!modern) return content;

    // 固定行高下优先减少文本行数，最小缩放或大字体时再等比收纳整块描述。
    return LayoutBuilder(
      builder: (context, constraints) {
        final scaler = MediaQuery.textScalerOf(context);
        final header =
            scaler.scale(compact ? 14 : 16) * 1.25 * maxLines +
            (subtitle.isEmpty ? 0 : scaler.scale(12) * 1.3);
        final footer = math.max(
          (rating == null
                  ? 0
                  : compact
                  ? 14
                  : 18) +
              scaler.scale(12) * 1.25 * descriptionLines,
          badge == null ? 0.0 : scaler.scale(12) * 1.5 + 8,
        );
        final height = math.max(constraints.maxHeight, header + footer + 8);
        final width = math.max(
          constraints.maxWidth,
          badge == null ? 1.0 : 80.0,
        );
        if (height == constraints.maxHeight && width == constraints.maxWidth) {
          return content;
        }
        return FittedBox(
          alignment: Alignment.centerLeft,
          fit: BoxFit.scaleDown,
          child: SizedBox(height: height, width: width, child: content),
        );
      },
    );
  }
}

class _ReadingHistoryPainter extends CustomPainter {
  final int page;
  final int? maxPage;

  const _ReadingHistoryPainter(this.page, this.maxPage);

  @override
  void paint(Canvas canvas, Size size) {
    if (maxPage == null) {
      // 在中央绘制page
      final textPainter = TextPainter(
        text: TextSpan(
          text: "$page",
          style: TextStyle(fontSize: size.width * 0.8, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter.layout();
      textPainter.paint(
        canvas,
        Offset(
          (size.width - textPainter.width) / 2,
          (size.height - textPainter.height) / 2,
        ),
      );
    } else if (page == maxPage) {
      // 在中央绘制勾
      final paint = Paint()
        ..color = Colors.white
        ..strokeWidth = 2
        ..style = PaintingStyle.stroke;
      canvas.drawLine(
        Offset(size.width * 0.2, size.height * 0.5),
        Offset(size.width * 0.45, size.height * 0.75),
        paint,
      );
      canvas.drawLine(
        Offset(size.width * 0.45, size.height * 0.75),
        Offset(size.width * 0.85, size.height * 0.3),
        paint,
      );
    } else {
      // 在左上角绘制page, 在右下角绘制maxPage
      final textPainter = TextPainter(
        text: TextSpan(
          text: "$page",
          style: TextStyle(fontSize: size.width * 0.8, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter.layout();
      textPainter.paint(canvas, const Offset(0, 0));
      final textPainter2 = TextPainter(
        text: TextSpan(
          text: "/$maxPage",
          style: TextStyle(fontSize: size.width * 0.5, color: Colors.white),
        ),
        textDirection: TextDirection.ltr,
      );
      textPainter2.layout();
      textPainter2.paint(
        canvas,
        Offset(
          size.width - textPainter2.width,
          size.height - textPainter2.height,
        ),
      );
    }
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) {
    return oldDelegate is! _ReadingHistoryPainter ||
        oldDelegate.page != page ||
        oldDelegate.maxPage != maxPage;
  }
}

class SimpleComicTile extends StatelessWidget {
  const SimpleComicTile({
    super.key,
    required this.comic,
    this.onTap,
    this.withTitle = false,
    this.heroID,
    this.gaplessPlayback = false,
  });

  final Comic comic;

  final void Function()? onTap;

  final bool withTitle;

  final int? heroID;

  final bool gaplessPlayback;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme;
    Widget child = Container(
      width: 98,
      height: 136,
      decoration: modern != null
          ? modernComicCoverDecoration(context)
          : BoxDecoration(
              borderRadius: BorderRadius.circular(8),
              color: Theme.of(context).colorScheme.secondaryContainer,
            ),
      clipBehavior: Clip.antiAlias,
      child: _buildComicTileImage(
        context,
        comic,
        gaplessPlayback: gaplessPlayback,
      ),
    );

    if (_tileState(comic).hasNewUpdate) {
      child = Stack(
        children: [
          child,
          Positioned(
            left: modern == null ? 0 : null,
            right: modern == null ? null : 5,
            top: modern == null ? 0 : 5,
            child: Container(
              decoration: const BoxDecoration(
                borderRadius: BorderRadius.only(
                  bottomRight: Radius.circular(4),
                ),
              ),
              clipBehavior: Clip.antiAlias,
              child: _buildUpdateBadge(context, size: modern == null ? 24 : 21),
            ),
          ),
        ],
      );
    }

    if (heroID != null) {
      child = Hero(tag: "cover$heroID", child: child);
    }

    final open = onTap ?? () => _openComicEntry(context, comic, heroID);
    child = modern == null
        ? AnimatedTapRegion(borderRadius: 8, onTap: open, child: child)
        : ModernPress(
            liftOnHover: true,
            child: ClickInkWell(
              onTap: open,
              borderRadius: BorderRadius.circular(modern.coverRadius),
              child: child,
            ),
          );

    if (onTap == null) {
      final menu = ComicTile(comic: comic, heroID: heroID);
      child = GestureDetector(
        onLongPress: () => menu.onLongPress(context),
        onSecondaryTapDown: (details) => menu.onSecondaryTap(details, context),
        child: child,
      );
    }

    if (withTitle) {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          child,
          const SizedBox(height: 4),
          SizedBox(
            width: 92,
            child: Center(
              child: Text(
                comic.title.replaceAll('\n', ''),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: modern == null
                    ? null
                    : const TextStyle(
                        fontSize: 13,
                        height: 1.3,
                        fontWeight: FontWeight.w600,
                      ),
              ),
            ),
          ),
        ],
      );
    }

    return child;
  }
}
