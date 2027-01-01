import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/comic_widgets/comic_widgets.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/cloudflare.dart';
import 'package:venera_plus/routing/cloudflare.dart';

class ComicRecommendations extends StatefulWidget {
  const ComicRecommendations({
    super.key,
    required this.source,
    required this.comicId,
    required this.initialComics,
  });

  final ComicSource? source;
  final String comicId;
  final List<Comic>? initialComics;

  @override
  State<ComicRecommendations> createState() => _ComicRecommendationsState();
}

class _ComicRecommendationsState extends State<ComicRecommendations> {
  ComicSourceSession? _session;
  Object? _request;
  Res<List<Comic>>? _result;

  @override
  void didUpdateWidget(ComicRecommendations oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.comicId != oldWidget.comicId ||
        !identical(widget.source, oldWidget.source) ||
        (_session != null && _session != widget.source?.readingSession) ||
        widget.initialComics != oldWidget.initialComics) {
      _session = null;
      _request = null;
      _result = null;
    }
  }

  void _load() async {
    if (!mounted || _request != null || widget.initialComics != null) return;
    final source = widget.source;
    final load = source?.loadRecommendations;
    if (source == null || load == null) return;
    final session = source.readingSession;
    final registered = session.registered;
    if (registered != null && !identical(registered, source)) {
      setState(() => _result = const Res<List<Comic>>([]));
      return;
    }
    _session = session;
    final request = _request = Object();
    if (_result != null) setState(() => _result = null);
    Res<List<Comic>> result;
    try {
      result = await load(widget.comicId);
    } catch (error) {
      result = Res.error(error.toString());
    }
    if (!mounted || !identical(_request, request)) return;
    final current = session == source.readingSession;
    setState(() {
      _request = null;
      _result = current ? result : const Res<List<Comic>>([]);
    });
  }

  @override
  Widget build(BuildContext context) {
    final comics = widget.initialComics ?? _result?.dataOrNull;
    if (comics == null && widget.source?.loadRecommendations != null) {
      final result = _result;
      if (result?.errorMessage case final message?) {
        final challenge = CloudflareException.fromString(message);
        return SliverToBoxAdapter(
          child: ListTile(
            title: Text('Related'.tl),
            subtitle: challenge == null
                ? null
                : Text('Cloudflare verification required'.tl),
            trailing: Button.outlined(
              onPressed: challenge == null
                  ? _load
                  : () => passCloudflare(challenge, () {
                      if (mounted &&
                          identical(result, _result) &&
                          _session == widget.source?.readingSession) {
                        _load();
                      }
                    }),
              child: Text(challenge == null ? 'Retry'.tl : 'Verify'.tl),
            ),
          ),
        );
      }
      // 章节展开后推荐区的位置会变，按实际布局进入滚动缓存的时机加载。
      return SliverLayoutBuilder(
        builder: (context, constraints) {
          if (constraints.remainingCacheExtent > 0 && _request == null) {
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (_result == null) _load();
            });
          }
          return const SliverListLoadingIndicator();
        },
      );
    }
    if (comics == null || comics.isEmpty) {
      return const SliverPadding(padding: EdgeInsets.zero);
    }
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(child: ListTile(title: Text('Related'.tl))),
        SliverGridComics(comics: comics),
      ],
    );
  }
}
