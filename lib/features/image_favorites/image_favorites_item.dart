import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/layout.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/history/history.dart';
import 'package:venera_plus/features/image_favorites/image_favorites_gallery_page.dart';
import 'package:venera_plus/features/image_favorites/image_favorites_photo_view.dart';
import 'package:venera_plus/features/reader/reader.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/comic_open_settings.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/comic_navigation.dart';

class ImageFavoritesItem extends StatefulWidget {
  const ImageFavoritesItem({
    super.key,
    required this.imageFavoritesComic,
    required this.selectedImageFavorites,
    required this.addSelected,
    required this.selectImages,
    required this.multiSelectMode,
  });

  final ImageFavoritesComic imageFavoritesComic;
  final Function(ImageFavorite) addSelected;
  final ValueChanged<Iterable<ImageFavorite>> selectImages;
  final Map<ImageFavorite, bool> selectedImageFavorites;
  final bool multiSelectMode;

  @override
  State<ImageFavoritesItem> createState() => _ImageFavoritesItemState();
}

class _ImageFavoritesItemState extends State<ImageFavoritesItem> {
  Comic _comic(ImageFavoritesComic comic) => Comic(
    comic.title,
    '',
    comic.id,
    comic.subTitle,
    comic.tags,
    '',
    comic.sourceKey,
    comic.maxPage,
    null,
  );

  void goComicInfo(ImageFavoritesComic comic) {
    if (comic.sourceKey == 'local') {
      App.rootContext.to(() => ImageFavoritesGalleryPage(comic: comic));
      return;
    }
    App.mainNavigatorKey?.currentContext?.to(
      () => ComicPage(id: comic.id, sourceKey: comic.sourceKey),
    );
  }

  void goReaderPage(ImageFavoritesComic comic, int ep, int page) {
    App.rootContext.to(
      () => ReaderWithLoading(
        id: comic.id,
        sourceKey: comic.sourceKey,
        initialEp: ep,
        initialPage: page,
        initialNavigationSource: ReadingNavigationSource.userSeek,
      ),
    );
  }

  void readComic() {
    unawaited(
      openComicFromEntry(
        App.mainNavigatorKey?.currentContext ?? context,
        _comic(widget.imageFavoritesComic),
        read: true,
      ),
    );
  }

  void goPhotoView(ImageFavorite imageFavorite) {
    Navigator.of(App.rootContext).push(
      MaterialPageRoute(
        builder: (context) => ImageFavoritesPhotoView(
          comic: widget.imageFavoritesComic,
          imageFavorite: imageFavorite,
        ),
      ),
    );
  }

  void copyTitle() {
    Clipboard.setData(ClipboardData(text: widget.imageFavoritesComic.title));
    App.rootContext.showMessage(message: 'Copy the title successfully'.tl);
  }

  void onLongPress() {
    final renderBox = context.findRenderObject() as RenderBox;
    final location = renderBox.localToGlobal(
      renderBox.size.center(Offset.zero),
    );
    showMenu(location, context, centerHorizontally: true);
  }

  void onSecondaryTap(TapDownDetails details) {
    showMenu(details.globalPosition, context);
  }

  void showMenu(
    Offset location,
    BuildContext context, {
    bool centerHorizontally = false,
  }) {
    final entries = [
      if (widget.imageFavoritesComic.sourceKey != 'local') ...[
        MenuEntry(
          icon: Icons.chrome_reader_mode_outlined,
          text: 'Details'.tl,
          onClick: () {
            goComicInfo(widget.imageFavoritesComic);
          },
        ),
        if (!widget.multiSelectMode && !readComicOnTap)
          MenuEntry(
            icon: Icons.menu_book_outlined,
            text: 'Read'.tl,
            onClick: readComic,
          ),
      ],
      MenuEntry(
        icon: Icons.copy,
        text: 'Copy Title'.tl,
        onClick: () {
          copyTitle();
        },
      ),
      MenuEntry(
        icon: Icons.select_all,
        text: 'Select All'.tl,
        onClick: () => widget.selectImages(widget.imageFavoritesComic.images),
      ),
      if (!widget.multiSelectMode) ...[
        MenuEntry(
          icon: Icons.read_more,
          text: 'Photo View'.tl,
          onClick: () => goPhotoView(widget.imageFavoritesComic.images.first),
        ),
        MenuEntry(
          icon: Icons.grid_view,
          text: 'Gallery View'.tl,
          onClick: () {
            App.mainNavigatorKey?.currentContext?.to(
              () =>
                  ImageFavoritesGalleryPage(comic: widget.imageFavoritesComic),
            );
          },
        ),
      ],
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
    final imageFavorites = widget.imageFavoritesComic.images.toList();
    final modern = context.modernTheme;
    final radius = BorderRadius.circular(modern?.panelRadius ?? 8);
    final content = ClickInkWell(
      borderRadius: radius,
      onSecondaryTapDown: onSecondaryTap,
      onLongPress: onLongPress,
      onTap: () {
        if (widget.multiSelectMode) {
          for (var ele in widget.imageFavoritesComic.images) {
            widget.addSelected(ele);
          }
        } else {
          final comic = widget.imageFavoritesComic;
          if (comic.sourceKey == 'local' || !readComicOnTap) {
            goComicInfo(comic);
          } else {
            readComic();
          }
        }
      },
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          buildTop(imageFavorites.length),
          SizedBox(
            height: modern == null
                ? 145
                : 134 + MediaQuery.textScalerOf(context).scale(12) * 1.5,
            child: ListView.builder(
              scrollDirection: Axis.horizontal,
              itemBuilder: (context, index) =>
                  buildItem(context, imageFavorites[index]),
              itemCount: imageFavorites.length,
            ),
          ).paddingHorizontal(8),
          buildBottom(),
        ],
      ),
    );
    if (modern != null) {
      return ModernPanel(
        margin: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: content,
      );
    }
    return Container(
      margin: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        border: Border.all(
          color: context.colorScheme.outlineVariant,
          width: 0.6,
        ),
        borderRadius: radius,
      ),
      child: content,
    );
  }

  Widget buildItem(BuildContext context, ImageFavorite image) {
    final modern = context.modernTheme;
    final radius = BorderRadius.circular(modern?.coverRadius ?? 8);
    bool isSelected = widget.selectedImageFavorites[image] ?? false;
    int curPage = image.page;
    String pageText = curPage == firstPage
        ? '@a Cover'.tlParams({"a": image.epName})
        : curPage.toString();

    return ClickInkWell(
      onTap: () {
        // 单击去阅读页面, 跳转到当前点击的page
        if (widget.multiSelectMode) {
          widget.addSelected(image);
        } else {
          goReaderPage(widget.imageFavoritesComic, image.ep, curPage);
        }
      },
      onLongPress: () {
        if (widget.multiSelectMode) {
          widget.addSelected(image);
        } else {
          goPhotoView(image);
        }
      },
      borderRadius: radius,
      child: Container(
        width: 98,
        height: 128,
        decoration: BoxDecoration(
          borderRadius: radius,
          color: isSelected
              ? Theme.of(context).colorScheme.primaryContainer
              : null,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Column(
          children: [
            Container(
              height: 128,
              decoration: BoxDecoration(
                borderRadius: radius,
                color: Theme.of(context).colorScheme.secondaryContainer,
              ),
              clipBehavior: Clip.antiAlias,
              child: Hero(
                tag: imageFavoriteHeroTag(image),
                child: AnimatedImage(
                  image: ImageFavoritesProvider(image),
                  width: 96,
                  height: 128,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                ),
              ),
            ),
            if (modern != null) const SizedBox(height: 4),
            Text(
              pageText,
              style: modern == null
                  ? ts.s10
                  : Theme.of(context).textTheme.labelMedium,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ],
        ),
      ),
    ).paddingHorizontal(4);
  }

  Widget buildTop(int imageCount) {
    final modern = context.modernTheme;
    return Row(
      children: [
        Expanded(
          child: Text(
            widget.imageFavoritesComic.title,
            style: modern == null
                ? const TextStyle(fontWeight: FontWeight.w500, fontSize: 16.0)
                : Theme.of(context).textTheme.titleSmall,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            softWrap: true,
          ),
        ),
        if (!widget.multiSelectMode)
          IconButton(
            icon: const Icon(Icons.grid_view, size: 18),
            tooltip: 'Gallery View'.tl,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            onPressed: () {
              App.mainNavigatorKey?.currentContext?.to(
                () => ImageFavoritesGalleryPage(
                  comic: widget.imageFavoritesComic,
                ),
              );
            },
          ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: modern == null
                ? context.colorScheme.secondaryContainer
                : context.colorScheme.primaryContainer,
            borderRadius: BorderRadius.circular(modern?.controlRadius ?? 8),
          ),
          child: Text(
            "$imageCount/${widget.imageFavoritesComic.maxPageFromEp}",
            style: modern == null
                ? ts.s12
                : Theme.of(context).textTheme.labelMedium?.copyWith(
                    color: context.colorScheme.onPrimaryContainer,
                  ),
          ),
        ),
      ],
    ).paddingHorizontal(16).paddingVertical(8);
  }

  Widget buildBottom() {
    var enableTranslate = App.locale.languageCode == 'zh';
    String time = DateFormat(
      'yyyy-MM-dd',
    ).format(widget.imageFavoritesComic.time);
    List<String> tags = [];
    for (var tag in widget.imageFavoritesComic.tags) {
      var text = enableTranslate ? tag.translateTagsToCN : tag;
      if (text.contains(':')) {
        text = text.split(':').last;
      }
      tags.add(text);
      if (tags.length == 5) {
        break;
      }
    }
    var comicSource = ComicSource.find(widget.imageFavoritesComic.sourceKey);
    if (context.modernTheme != null) {
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
        child: Align(
          alignment: AlignmentDirectional.centerStart,
          child: Text(
            [time, comicSource?.name ?? 'Unknown'.tl, ...tags].join(' · '),
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: context.colorScheme.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      );
    }
    return Row(
      children: [
        Text(
          "$time | ${comicSource?.name ?? "Unknown"}",
          textAlign: TextAlign.left,
          style: const TextStyle(fontSize: 12.0),
        ).paddingRight(8),
        if (tags.isNotEmpty)
          Expanded(
            child: Text(
              tags
                  .map((e) => enableTranslate ? e.translateTagsToCN : e)
                  .join(" "),
              textAlign: TextAlign.right,
              style: const TextStyle(
                fontSize: 12.0,
                overflow: TextOverflow.ellipsis,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
      ],
    ).paddingHorizontal(8).paddingBottom(8);
  }
}
