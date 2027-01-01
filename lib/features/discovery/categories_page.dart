import 'package:flutter/material.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/global_state.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/page_jump_target.dart';

import 'ranking_page.dart';

class SourceCategoryView extends StatefulWidget {
  const SourceCategoryView({
    required this.sourceKey,
    required this.data,
    super.key,
  });

  final String sourceKey;
  final CategoryData data;

  static bool canRefresh(CategoryData? data) =>
      data?.categories.any(
        (part) => part.enableRandom || part is DynamicCategoryPart,
      ) ??
      false;

  @override
  State<SourceCategoryView> createState() => SourceCategoryViewState();
}

class SourceCategoryViewState extends AutomaticGlobalState<SourceCategoryView>
    with AutomaticKeepAliveClientMixin<SourceCategoryView> {
  @override
  Object? get key => 'category:${widget.sourceKey}';

  final ScrollController _scrollController = ScrollController();

  ScrollController get scrollController => _scrollController;

  void toTop() {
    if (_scrollController.hasClients) {
      _scrollController.animateTo(
        _scrollController.position.minScrollExtent,
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeInOut,
      );
    }
  }

  @override
  void refresh() {
    if (mounted) {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant SourceCategoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data ||
        oldWidget.sourceKey != widget.sourceKey) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final categoryData = widget.data;

    var children = <Widget>[];
    if (categoryData.enableRankingPage || categoryData.buttons.isNotEmpty) {
      children.add(buildTitle(categoryData.title));
      children.add(
        Padding(
          padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
          child: Wrap(
            children: [
              if (categoryData.enableRankingPage)
                buildTag("Ranking".tl, () {
                  context.to(() => RankingPage(categoryKey: categoryData.key));
                }, featured: true),
              for (var buttonData in categoryData.buttons)
                buildTag(buttonData.label.tl, buttonData.onTap, featured: true),
            ],
          ),
        ),
      );
    }

    for (var part in categoryData.categories) {
      if (part.enableRandom) {
        children.add(
          StatefulBuilder(
            builder: (context, updater) {
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  buildTitle(part.title, onRefresh: () => updater(() {})),
                  buildTags(part.categories),
                ],
              );
            },
          ),
        );
      } else {
        children.add(buildTitle(part.title));
        children.add(buildTags(part.categories));
      }
    }

    return SmoothCustomScrollView(
      key: PageStorageKey('category_${widget.sourceKey}'),
      controller: _scrollController,
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: children,
          ),
        ),
        const SliverPadding(padding: EdgeInsets.only(bottom: 24)),
      ],
    );
  }

  Widget buildTitle(String title, {VoidCallback? onRefresh}) {
    return Builder(
      builder: (context) {
        final modern = context.modernTheme != null;
        final heading = Text(
          title.tl,
          style: modern
              ? Theme.of(context).textTheme.titleMedium
              : const TextStyle(fontSize: 20, fontWeight: FontWeight.w500),
          maxLines: onRefresh == null ? null : (modern ? 2 : 1),
          overflow: onRefresh == null ? null : TextOverflow.ellipsis,
        );
        return Padding(
          padding: !modern
              ? const EdgeInsets.fromLTRB(16, 10, 5, 10)
              : onRefresh == null
              ? const EdgeInsets.fromLTRB(16, 12, 16, 8)
              : const EdgeInsets.symmetric(horizontal: 16),
          child: onRefresh == null
              ? heading
              : Row(
                  children: [
                    Expanded(child: heading),
                    IconButton(
                      tooltip: modern ? 'Refresh'.tl : null,
                      onPressed: onRefresh,
                      icon: const Icon(Icons.refresh),
                    ),
                  ],
                ),
        );
      },
    );
  }

  Widget buildTags(List<CategoryItem> categories) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 16),
      child: Wrap(
        children: List<Widget>.generate(
          categories.length,
          (index) => buildCategory(categories[index]),
        ),
      ),
    );
  }

  Widget buildCategory(CategoryItem c) {
    return buildTag(c.label, () {
      var context = App.mainNavigatorKey!.currentContext!;
      c.target.jump(context);
    });
  }

  Widget buildTag(String label, VoidCallback onClick, {bool featured = false}) {
    return Builder(
      builder: (context) {
        final modern = context.modernTheme;
        final colors = context.colorScheme;
        final radius = BorderRadius.circular(modern?.controlRadius ?? 8);
        final text = Theme.of(context).textTheme;
        return Padding(
          padding: modern == null
              ? const EdgeInsets.fromLTRB(8, 6, 8, 6)
              : const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
          child: Material(
            borderRadius: radius,
            color: modern == null
                ? colors.primaryContainer.toOpacity(0.72)
                : featured
                ? colors.primaryContainer
                : colors.surfaceContainer,
            child: ClickInkWell(
              borderRadius: radius,
              onTap: onClick,
              child: modern == null
                  ? Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Text(label),
                    )
                  : Container(
                      constraints: const BoxConstraints(
                        minHeight: 44,
                        minWidth: 48,
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 8,
                      ),
                      child: Center(
                        widthFactor: 1,
                        heightFactor: 1,
                        child: Text(
                          label,
                          textAlign: TextAlign.center,
                          style: featured
                              ? text.labelLarge?.copyWith(
                                  color: colors.onPrimaryContainer,
                                )
                              : text.bodyMedium,
                        ),
                      ),
                    ),
            ),
          ),
        );
      },
    );
  }
}
