import 'package:flutter/material.dart';
import 'package:sliver_tools/sliver_tools.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/image.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/consts.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/image_provider/cached_image.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';

class ComicThumbnails extends StatefulWidget {
  const ComicThumbnails({
    super.key,
    required this.comicId,
    required this.sourceKey,
    required this.initialThumbnails,
    required this.loadComicThumbnail,
    required this.readPage,
  });

  final String comicId;
  final String sourceKey;
  final List<String> initialThumbnails;
  final ComicThumbnailLoader? loadComicThumbnail;
  final void Function(int page) readPage;

  @override
  State<ComicThumbnails> createState() => _ComicThumbnailsState();
}

class _ComicThumbnailsState extends State<ComicThumbnails> {
  late List<String> thumbnails;

  bool isInitialLoading = true;

  String? next;

  String? error;

  bool isLoading = false;

  @override
  void initState() {
    super.initState();
    thumbnails = List.from(widget.initialThumbnails);
    loadNext();
  }

  void loadNext() async {
    if (!mounted || isLoading) return;
    final loadComicThumbnail = widget.loadComicThumbnail;
    if (loadComicThumbnail == null || (!isInitialLoading && next == null)) {
      return;
    }
    setState(() {
      isLoading = true;
      error = null;
    });
    Res<List<String>> res;
    try {
      res = await loadComicThumbnail(widget.comicId, next);
    } catch (exception) {
      res = Res.error(exception.toString());
    }
    if (!mounted) return;
    setState(() {
      isLoading = false;
      error = res.errorMessage;
      if (res.success) {
        thumbnails.addAll(res.data);
        next = res.subData;
        isInitialLoading = false;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return MultiSliver(
      children: [
        SliverToBoxAdapter(child: ListTile(title: Text("Preview".tl))),
        SliverGrid(
          delegate: SliverChildBuilderDelegate((context, index) {
            if (index == thumbnails.length - 1 &&
                error == null &&
                !isLoading &&
                next != null) {
              final cursor = next;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (next == cursor && error == null) loadNext();
              });
            }
            var url = thumbnails[index];
            ImagePart? part;
            if (url.contains('@')) {
              var params = url.split('@')[1].split('&');
              url = url.split('@')[0];
              double? x1, y1, x2, y2;
              try {
                for (var p in params) {
                  if (p.startsWith('x')) {
                    var r = p.split('=')[1];
                    x1 = double.parse(r.split('-')[0]);
                    x2 = double.parse(r.split('-')[1]);
                  }
                  if (p.startsWith('y')) {
                    var r = p.split('=')[1];
                    y1 = double.parse(r.split('-')[0]);
                    y2 = double.parse(r.split('-')[1]);
                  }
                }
              } catch (_) {
                // ignore
              }
              part = ImagePart(x1: x1, y1: y1, x2: x2, y2: y2);
            }
            final radius = BorderRadius.circular(
              context.modernTheme?.coverRadius ?? 8,
            );
            return Padding(
              padding: context.width < changePoint
                  ? const EdgeInsets.all(4)
                  : const EdgeInsets.all(8),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Expanded(
                    child: ClickInkWell(
                      onTap: () => widget.readPage(index + 1),
                      borderRadius: radius,
                      child: Container(
                        foregroundDecoration: BoxDecoration(
                          borderRadius: radius,
                          border: Border.all(
                            color: context.modernTheme == null
                                ? context.colorScheme.outline
                                : context.colorScheme.outlineVariant,
                          ),
                        ),
                        decoration: BoxDecoration(borderRadius: radius),
                        width: double.infinity,
                        height: double.infinity,
                        clipBehavior: Clip.antiAlias,
                        child: AnimatedImage(
                          image: CachedImageProvider(
                            url,
                            sourceKey: widget.sourceKey,
                          ),
                          fit: BoxFit.contain,
                          width: double.infinity,
                          height: double.infinity,
                          part: part,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text((index + 1).toString()),
                ],
              ),
            );
          }, childCount: thumbnails.length),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 200,
            childAspectRatio: 0.68,
          ),
        ),
        if (error != null)
          SliverToBoxAdapter(
            child: Column(
              children: [
                Text(error!),
                Button.outlined(onPressed: loadNext, child: Text("Retry".tl)),
              ],
            ),
          )
        else if (isLoading)
          const SliverListLoadingIndicator(),
        if (context.modernTheme == null)
          const SliverToBoxAdapter(child: Divider()),
      ],
    );
  }
}
