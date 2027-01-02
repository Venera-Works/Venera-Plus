import 'package:flutter/material.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/search/search.dart';
import 'package:venera_plus/features/settings/setting_components.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/keyword_settings_store.dart';
import 'package:venera_plus/foundation/search_history.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'keyword_blocking.dart';

class ExploreSettings extends StatelessWidget {
  const ExploreSettings({super.key});

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Search'.tl)),
        SettingPartTitle(title: 'Search Sources'.tl, icon: Icons.search),
        PopupWindowSetting(
          entry: SettingEntry.searchSources,
          builder: setSearchSourcesWidget,
        ),
        ListenableBuilder(
          listenable: Listenable.merge([
            appdata.settings,
            ComicSourceManager(),
          ]),
          builder: (context, _) => _defaultSearchTarget(context),
        ),
        SettingPartTitle(
          title: 'Aggregated search'.tl,
          icon: Icons.travel_explore,
        ),
        SelectSetting(
          entry: SettingEntry.aggregateSearchMode,
          settingKey: 'aggregateSearchMode',
          optionTranslation: {
            'all': 'All sources'.tl,
            'subset': 'Custom sources'.tl,
          },
          onChanged: initializeAggregateSearchSources,
        ),
        ListenableBuilder(
          listenable: Listenable.merge([
            appdata.settings,
            ComicSourceManager(),
          ]),
          builder: (context, _) {
            if (!usesAggregateSearchSubset) return const SizedBox.shrink();
            final count = aggregateSearchTargets().length;
            return PopupWindowSetting(
              entry: SettingEntry.aggregateSources,
              subtitle: count > 0
                  ? '@count sources'.tlParams({'count': count})
                  : enabledSearchTargets().isEmpty
                  ? 'No Search Sources'.tl
                  : 'Please select at least one search source'.tl,
              builder: _aggregateSources,
            );
          },
        ),
        SettingPartTitle(title: 'Filters'.tl, icon: Icons.filter_alt_outlined),
        SelectSetting(
          entry: SettingEntry.autoAddLanguageFilter,
          settingKey: "autoAddLanguageFilter",
          help: 'Only some search sources support automatic language filtering.'
              .tl,
          optionTranslation: {
            'none': "None".tl,
            'chinese': 'Chinese'.tl,
            'english': 'English'.tl,
            'japanese': 'Japanese'.tl,
          },
        ),
      ]),
    );
  }

  Widget _defaultSearchTarget(BuildContext context) {
    final sources = enabledSearchTargets();
    final options = <String?, String>{
      null: 'Automatic (first available)'.tl,
      SearchHistoryEntry.aggregatedSourceKey: 'Aggregated'.tl,
      for (final target in sources) target.key: target.name,
    };
    final saved = appdata.settings['defaultSearchTarget'];
    // 暂时停用的源重新启用后仍可恢复。只有主动选择才会覆盖原设置。
    final selected = options.containsKey(saved) ? saved : null;
    final keys = options.keys.toList();
    final current = selected == null
        ? "${options[null]} · ${sources.firstOrNull?.name ?? 'No Search Sources'.tl}"
        : options[selected]!;
    return LayoutBuilder(
      builder: (context, constraints) => Select(
        title: Text(SettingEntry.defaultSearchTarget.title),
        current: current,
        values: options.values.toList(),
        selectedIndex: keys.indexOf(selected),
        compact: constraints.maxWidth < 450,
        minWidth: 64,
        onTap: (index) {
          appdata.settings['defaultSearchTarget'] = keys[index];
          appdata.saveData();
        },
      ),
    ).markSetting(context, SettingEntry.defaultSearchTarget);
  }

  Widget _aggregateSources() => PopUpWidgetScaffold(
    title: SettingEntry.aggregateSources.title,
    body: ListenableBuilder(
      listenable: Listenable.merge([appdata.settings, ComicSourceManager()]),
      builder: (context, _) {
        final sources = enabledSearchTargets();
        if (sources.isEmpty) return Center(child: Text('No Search Sources'.tl));
        return SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: AggregateSourcePicker(sources: sources),
        );
      },
    ),
  );
}

class BlockingSettings extends StatelessWidget {
  const BlockingSettings({super.key});

  @override
  Widget build(BuildContext context) {
    return SmoothCustomScrollView(
      slivers: settingsSlivers(context, [
        SliverAppbar(title: Text('Blocking rules'.tl)),
        for (final target in BlockedKeywordList.values)
          ListenableBuilder(
            listenable: appdata.settings,
            builder: (context, _) {
              final comments = target == BlockedKeywordList.comments;
              return PopupWindowSetting(
                entry: comments
                    ? SettingEntry.commentKeywordBlocking
                    : SettingEntry.comicKeywordBlocking,
                subtitle: '@count rules'.tlParams({
                  'count': (appdata.settings[target.key] as List).length,
                }),
                builder: () => KeywordBlockingSettings(comments: comments),
              );
            },
          ),
      ]),
    );
  }
}

Widget setExplorePagesWidget() {
  var pages = <String, String>{};
  for (var c in ComicSource.all()) {
    for (var page in c.explorePages) {
      pages[page.title] = page.title.ts(c.key);
    }
  }
  return MultiPagesFilter(
    title: SettingEntry.explorePages.title,
    settingsIndex: "explore_pages",
    pages: pages,
  );
}

Widget setCategoryPagesWidget() {
  var pages = <String, String>{};
  for (var c in ComicSource.all()) {
    if (c.categoryData != null) {
      pages[c.categoryData!.key] = c.categoryData!.title;
    }
  }
  return MultiPagesFilter(
    title: SettingEntry.categoryPages.title,
    settingsIndex: "categories",
    pages: pages,
  );
}

Widget setFavoritesPagesWidget() {
  var pages = <String, String>{};
  for (var c in ComicSource.all()) {
    if (c.favoriteData != null) {
      pages[c.favoriteData!.key] = c.favoriteData!.title;
    }
  }
  return MultiPagesFilter(
    title: SettingEntry.networkFavoritePages.title,
    settingsIndex: "favorites",
    pages: pages,
  );
}

Widget setSearchSourcesWidget() {
  final targets = allSearchTargets();
  return MultiPagesFilter(
    title: SettingEntry.searchSources.title,
    settingsIndex: "searchSources",
    pages: {for (final target in targets) target.key: target.name},
    initialKeys: searchSourceOrder(targets),
    onSelectionChanged: (keys) => saveLibrarySearchSelection(targets, keys),
  );
}
