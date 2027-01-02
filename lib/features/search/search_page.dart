import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:sliver_tools/sliver_tools.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/components/select.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/global_state.dart';
import 'package:venera_plus/routing/app_links.dart';
import 'package:venera_plus/routing/settings.dart';
import 'package:venera_plus/foundation/extensions.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/foundation/search_history.dart';

import 'package:venera_plus/features/comic_details/comic_details.dart';
import 'aggregated_search_page.dart';
import 'library_tag_picker.dart';
import 'search_result_page.dart';
import 'search_shortcuts.dart';
import 'search_options.dart';
import 'search_targets.dart';

class SearchPage extends StatefulWidget {
  const SearchPage({super.key});

  @override
  State<SearchPage> createState() => _SearchPageState();
}

class _SearchPageState extends State<SearchPage> {
  late final SearchBarController controller;

  late List<String> searchSources;

  String searchTarget = "";

  SearchPageData get currentSearchPageData =>
      findSearchTarget(searchTarget)!.searchPageData;

  bool aggregatedSearch = false;

  var focusNode = FocusNode();

  var options = <String>[];

  void update() {
    if (mounted) setState(() {});
  }

  bool _canSearchAggregate() {
    if (!usesAggregateSearchSubset || aggregateSearchTargets().isNotEmpty) {
      return true;
    }
    context.showMessage(message: 'Please select at least one search source'.tl);
    return false;
  }

  void search([String? text]) {
    final keyword = text ?? controller.text;
    if (aggregatedSearch && !_canSearchAggregate()) return;
    if (searchSources.isEmpty) return;
    if (aggregatedSearch) {
      context
          .to(() => AggregatedSearchPage(keyword: keyword))
          .then((_) => update());
    } else {
      context
          .to(
            () => SearchResultPage(
              text: keyword,
              sourceKey: searchTarget,
              options: options,
            ),
          )
          .then((_) => update());
    }
  }

  Future<void> openHistory(SearchHistoryEntry entry) async {
    final isAggregate =
        entry.sourceKey == SearchHistoryEntry.aggregatedSourceKey;
    if (isAggregate && !_canSearchAggregate()) return;
    if (searchSources.isEmpty) {
      manageSearchSources();
      return;
    }
    if (isAggregate) {
      await context.to(() => AggregatedSearchPage(keyword: entry.keyword));
    } else {
      var key = entry.sourceKey;
      final unavailable = !searchSources.contains(key);
      if (unavailable) {
        final replacement = await showDialog<String>(
          context: context,
          builder: (context) => SimpleDialog(
            title: Text(
              'This search source is unavailable. Choose another source.'.tl,
            ),
            children: [
              for (final source in enabledSearchTargets())
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(context, source.key),
                  child: Text(source.name),
                ),
            ],
          ),
        );
        if (!mounted || replacement == null) return;
        key = replacement;
      }
      if (!mounted) return;
      await context.to(
        () => SearchResultPage(
          text: entry.keyword,
          sourceKey: key,
          historyEntry: unavailable ? null : entry,
        ),
      );
    }
    update();
  }

  var suggestions = <Pair<String, TranslationType>>[];

  bool canHandleUrl(String text) {
    if (!text.isURL) return false;
    for (var source in ComicSource.all()) {
      if (source.linkHandler != null) {
        var uri = Uri.parse(text);
        if (source.linkHandler!.domains.contains(uri.host)) {
          return true;
        }
      }
    }
    return false;
  }

  void findSuggestions() {
    var text = controller.text.split(" ").last;
    var suggestions = this.suggestions;

    suggestions.clear();

    if (canHandleUrl(controller.text)) {
      suggestions.add(Pair("**URL**", TranslationType.other));
    } else {
      var text = controller.text;

      for (var comicSource in ComicSource.all()) {
        if (comicSource.idMatcher?.hasMatch(text) ?? false) {
          suggestions.add(
            Pair("**${comicSource.key}**", TranslationType.other),
          );
        }
      }
    }

    if (ComicSource.find(searchTarget)?.enableTagsSuggestions != true) {
      update();
      return;
    }

    bool check(String text, String key, String value) {
      if (text.removeAllBlank == "") {
        return false;
      }
      if (key.length >= text.length && key.substring(0, text.length) == text ||
          (key.contains(" ") &&
              key.split(" ").last.length >= text.length &&
              key.split(" ").last.substring(0, text.length) == text)) {
        return true;
      } else if (value.length >= text.length && value.contains(text)) {
        return true;
      }
      return false;
    }

    void find(Map<String, String> map, TranslationType type) {
      for (var element in map.entries) {
        if (suggestions.length > 100) {
          break;
        }
        if (check(text, element.key, element.value)) {
          suggestions.add(Pair(element.key, type));
        }
      }
    }

    find(TagsTranslation.femaleTags, TranslationType.female);
    find(TagsTranslation.maleTags, TranslationType.male);
    find(TagsTranslation.parodyTags, TranslationType.parody);
    find(TagsTranslation.characterTranslations, TranslationType.character);
    find(TagsTranslation.otherTags, TranslationType.other);
    find(TagsTranslation.mixedTags, TranslationType.mixed);
    find(TagsTranslation.languageTranslations, TranslationType.language);
    find(TagsTranslation.artistTags, TranslationType.artist);
    find(TagsTranslation.groupTags, TranslationType.group);
    find(TagsTranslation.cosplayerTags, TranslationType.cosplayer);
    update();
  }

  @override
  void initState() {
    findSearchSources();
    var defaultSearchTarget = appdata.settings['defaultSearchTarget'];
    if (defaultSearchTarget == SearchHistoryEntry.aggregatedSourceKey) {
      aggregatedSearch = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && aggregatedSearch) initializeAggregateSearchSources();
      });
    } else if (defaultSearchTarget != null &&
        searchSources.contains(defaultSearchTarget)) {
      searchTarget = defaultSearchTarget;
    }
    controller = SearchBarController(onSearch: search);
    appdata.settings.addListener(updateSearchSourcesIfNeeded);
    ComicSourceManager().addListener(sourcesChanged);
    super.initState();
  }

  @override
  void dispose() {
    focusNode.dispose();
    appdata.settings.removeListener(updateSearchSourcesIfNeeded);
    ComicSourceManager().removeListener(sourcesChanged);
    super.dispose();
  }

  void findSearchSources() {
    searchSources = [for (final target in enabledSearchTargets()) target.key];
    if (!searchSources.contains(searchTarget)) {
      searchTarget = searchSources.firstOrNull ?? "";
      options = [];
    }
  }

  void sourcesChanged() {
    findSearchSources();
    update();
  }

  void updateSearchSourcesIfNeeded() {
    var old = searchSources;
    findSearchSources();
    if (!aggregatedSearch && old.isEqualTo(searchSources)) {
      return;
    }
    setState(() {});
  }

  void manageSearchSources() {
    showPopUpWidget(App.rootContext, setSearchSourcesWidget());
  }

  Widget buildEmpty() {
    var msg = "No Search Sources".tl;
    msg += '\n';
    VoidCallback onTap;
    if (allSearchTargets().isEmpty) {
      msg += "Please add some sources".tl;
      onTap = () {
        context.to(() => const ContentSourcesPage());
      };
    } else {
      msg += "Please check your settings".tl;
      onTap = manageSearchSources;
    }
    return NetworkError(
      message: msg,
      retry: onTap,
      withAppbar: true,
      buttonText: "Manage".tl,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (searchSources.isEmpty) {
      return Scaffold(
        body: CustomScrollView(
          slivers: [
            SliverToBoxAdapter(
              child: SizedBox(height: 280, child: buildEmpty()),
            ),
            _SearchHistory(search, openHistory),
          ],
        ),
      );
    }
    return Scaffold(
      body: SmoothCustomScrollView(slivers: buildSlivers().toList()),
    );
  }

  Iterable<Widget> buildSlivers() sync* {
    yield SliverSearchBar(
      controller: controller,
      fromNavigation: true,
      onChanged: (s) {
        findSuggestions();
      },
      focusNode: focusNode,
    );
    if (suggestions.isNotEmpty) {
      yield buildSuggestions(context);
    } else {
      yield buildSearchTarget();
      final choices = buildSearchOptions();
      yield AnimationPolicy.reduceMotionOf(context)
          ? choices
          : SliverAnimatedPaintExtent(
              duration: const Duration(milliseconds: 200),
              child: choices,
            );
      yield const SearchShortcutsSliver();
      yield _SearchHistory(search, openHistory);
    }
  }

  Widget buildSearchTarget() {
    final modern = context.modernTheme != null;
    final sources = enabledSearchTargets();
    final chooseSubset = aggregatedSearch && usesAggregateSearchSubset;
    return SliverToBoxAdapter(
      child: Container(
        width: double.infinity,
        margin: modern ? const EdgeInsets.fromLTRB(12, 12, 12, 4) : null,
        decoration: modern
            ? BoxDecoration(
                color: context.colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(
                  context.modernTheme!.panelRadius,
                ),
              )
            : null,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: modern ? null : const Icon(Icons.search),
              titleTextStyle: modern
                  ? Theme.of(context).textTheme.titleMedium
                  : null,
              title: Text("Search in".tl),
              trailing: IconButton(
                tooltip: 'Search Sources'.tl,
                icon: Icon(modern ? Icons.settings_outlined : Icons.settings),
                onPressed: manageSearchSources,
              ),
            ),
            if (chooseSubset)
              AggregateSourcePicker(sources: sources)
            else
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final source in sources)
                    OptionChip(
                      text: source.name,
                      isSelected:
                          searchTarget == source.key || aggregatedSearch,
                      onTap: () {
                        if (aggregatedSearch || searchTarget == source.key) {
                          return;
                        }
                        setState(() {
                          searchTarget = source.key;
                          useDefaultOptions();
                        });
                      },
                    ),
                ],
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text("Aggregated Search".tl),
              leading: Checkbox(
                value: aggregatedSearch,
                onChanged: (value) {
                  setState(() {
                    aggregatedSearch = value ?? false;
                  });
                  if (aggregatedSearch) initializeAggregateSearchSources();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  void useDefaultOptions() {
    final searchOptions = currentSearchPageData.searchOptions ?? [];
    options = defaultSearchOptions(searchOptions);
  }

  Widget buildSearchOptions() {
    if (aggregatedSearch) {
      return const SliverToBoxAdapter(child: SizedBox());
    }

    var children = <Widget>[];

    final loadTags = currentSearchPageData.loadTags;
    if (loadTags != null) {
      return SliverToBoxAdapter(
        child: LibrarySearchTagFilter(
          key: ValueKey(searchTarget),
          loadTags: loadTags,
          selected: options,
          onChanged: (tags) => setState(() => options = tags),
        ),
      );
    }

    final searchOptions = currentSearchPageData.searchOptions ?? [];
    if (validatedSearchOptions(searchOptions, options) == null) {
      useDefaultOptions();
    }
    if (searchOptions.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox());
    }
    for (int i = 0; i < searchOptions.length; i++) {
      final option = searchOptions[i];
      children.add(
        SearchOptionWidget(
          option: option,
          value: options[i],
          onChanged: (value) {
            options[i] = value;
            update();
          },
          sourceKey: searchTarget,
        ),
      );
    }

    return SliverToBoxAdapter(
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: children,
        ),
      ),
    );
  }

  Widget buildSuggestions(BuildContext context) {
    bool check(String text, String key, String value) {
      if (text.removeAllBlank == "") {
        return false;
      }
      if (key.length >= text.length && key.substring(0, text.length) == text ||
          (key.contains(" ") &&
              key.split(" ").last.length >= text.length &&
              key.split(" ").last.substring(0, text.length) == text)) {
        return true;
      } else if (value.length >= text.length && value.contains(text)) {
        return true;
      }
      return false;
    }

    void onSelected(String text, TranslationType? type) {
      var words = controller.text.split(" ");
      if (words.length >= 2 &&
          check(
            "${words[words.length - 2]} ${words[words.length - 1]}",
            text,
            text.translateTagsToCN,
          )) {
        controller.text = controller.text.replaceLast(
          "${words[words.length - 2]} ${words[words.length - 1]}",
          "",
        );
      } else {
        controller.text = controller.text.replaceLast(
          words[words.length - 1],
          "",
        );
      }
      final source = ComicSource.find(searchTarget);
      String insert;
      if (source?.onTagSuggestionSelected != null) {
        insert = source!.onTagSuggestionSelected!(type?.name ?? '', text);
      } else {
        var t = text;
        if (t.contains(' ')) t = "'$t'";
        insert = type != null ? "${type.name}:$t" : t;
      }
      controller.text += "$insert ";
      suggestions.clear();
      update();
      focusNode.requestFocus();
    }

    bool showMethod = MediaQuery.of(context).size.width < 600;
    bool showTranslation = App.locale.languageCode == "zh";
    Widget buildItem(Pair<String, TranslationType> value) {
      if (value.left == "**URL**") {
        return ListTile(
          leading: const Icon(Icons.link),
          title: Text("Open link".tl),
          subtitle: Text(
            controller.text,
            maxLines: 1,
            overflow: TextOverflow.fade,
          ),
          trailing: const Icon(Icons.arrow_right),
          onTap: () {
            setState(() {
              suggestions.clear();
            });
            handleAppLink(Uri.parse(controller.text));
          },
        );
      }

      if (RegExp(r"^\*\*.*\*\*$").hasMatch(value.left)) {
        var key = value.left.substring(2, value.left.length - 2);
        var comicSource = ComicSource.find(key);
        if (comicSource == null) {
          return const SizedBox();
        }
        return ListTile(
          leading: const Icon(Icons.link),
          title: Text("${"Open comic".tl}: ${comicSource.name}"),
          subtitle: Text(
            controller.text,
            maxLines: 1,
            overflow: TextOverflow.fade,
          ),
          trailing: const Icon(Icons.arrow_right),
          onTap: () {
            context.to(() => ComicPage(sourceKey: key, id: controller.text));
          },
        );
      }

      var subTitle = TagsTranslation.translationTagWithNamespace(
        value.left,
        value.right.name,
      );
      return ListTile(
        title: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Expanded(child: Text(value.left)),
            if (!showMethod) const SizedBox(width: 12),
            if (!showMethod && showTranslation)
              Text(
                subTitle,
                style: TextStyle(
                  fontSize: 14,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
          ],
        ),
        subtitle: (showMethod && showTranslation) ? Text(subTitle) : null,
        trailing: Text(value.right.name, style: const TextStyle(fontSize: 13)),
        onTap: () => onSelected(value.left, value.right),
      );
    }

    final modern = context.modernTheme != null;
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: ListTile(
            leading: modern ? null : const Icon(Icons.hub_outlined),
            titleTextStyle: modern
                ? Theme.of(context).textTheme.titleMedium
                : null,
            title: Text("Suggestions".tl),
            trailing: Tooltip(
              message: "Clear".tl,
              child: IconButton(
                icon: const Icon(Icons.clear_all),
                onPressed: () {
                  suggestions.clear();
                  update();
                },
              ),
            ),
          ),
        ),
        SliverList(
          delegate: SliverChildBuilderDelegate((context, index) {
            return buildItem(suggestions[index]);
          }, childCount: suggestions.length),
        ),
      ],
    );
  }
}

class AggregateSourcePicker extends StatelessWidget {
  const AggregateSourcePicker({super.key, required this.sources});

  final List<SearchTarget> sources;

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final selected = aggregateSearchSourceKeys(sources);
    final enabled = sources.map((source) => source.key);
    final hasSelection = enabled.any(selected.contains);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final source in sources)
              FilterChip(
                label: Text(
                  source.name,
                  maxLines: modern ? 2 : null,
                  overflow: modern ? TextOverflow.ellipsis : null,
                ),
                selected: selected.contains(source.key),
                onSelected: (checked) {
                  final keys = aggregateSearchSourceKeys(sources);
                  if (checked) {
                    keys.add(source.key);
                  } else {
                    keys.remove(source.key);
                  }
                  saveAggregateSearchSources(keys);
                },
              ),
          ],
        ),
        Wrap(
          spacing: 8,
          children: [
            TextButton(
              onPressed: enabled.every(selected.contains)
                  ? null
                  : () => saveAggregateSearchSources(
                      aggregateSearchSourceKeys(sources)..addAll(enabled),
                    ),
              child: Text('Select All'.tl),
            ),
            TextButton(
              onPressed: selected.isEmpty
                  ? null
                  : () => saveAggregateSearchSources(const []),
              child: Text('Deselect All'.tl),
            ),
          ],
        ),
        if (!hasSelection) Text('Please select at least one search source'.tl),
      ],
    );
  }
}

class SearchOptionWidget extends StatelessWidget {
  const SearchOptionWidget({
    super.key,
    required this.option,
    required this.value,
    required this.onChanged,
    required this.sourceKey,
  });

  final SearchOptions option;

  final String value;

  final void Function(String) onChanged;

  final String sourceKey;

  @override
  Widget build(BuildContext context) {
    final dropdownKeys = option.type == 'dropdown'
        ? option.options.keys.toList(growable: false)
        : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          titleTextStyle: context.modernTheme == null
              ? null
              : Theme.of(context).textTheme.titleSmall,
          title: Text(option.label.ts(sourceKey)),
        ),
        if (option.type == 'select')
          Wrap(
            runSpacing: 8,
            spacing: 8,
            children: option.options.entries.map((e) {
              return OptionChip(
                text: e.value.ts(sourceKey),
                isSelected: value == e.key,
                onTap: () {
                  onChanged(e.key);
                },
              );
            }).toList(),
          ),
        if (option.type == 'multi-select')
          Wrap(
            runSpacing: 8,
            spacing: 8,
            children: option.options.entries.map((e) {
              return OptionChip(
                text: e.value.ts(sourceKey),
                isSelected: (jsonDecode(value) as List).contains(e.key),
                onTap: () {
                  var list = jsonDecode(value) as List;
                  if (list.contains(e.key)) {
                    list.remove(e.key);
                  } else {
                    list.add(e.key);
                  }
                  onChanged(jsonEncode(list));
                },
              );
            }).toList(),
          ),
        if (dropdownKeys != null)
          Select(
            current: option.options[value]?.ts(sourceKey),
            values: option.options.values
                .map((label) => label.ts(sourceKey))
                .toList(growable: false),
            selectedIndex: dropdownKeys.indexOf(value),
            onTap: (index) => onChanged(dropdownKeys[index]),
            minWidth: 96,
          ),
      ],
    );
  }
}

class _SearchHistory extends StatefulWidget {
  const _SearchHistory(this.search, this.openHistory);

  final void Function(String) search;
  final Future<void> Function(SearchHistoryEntry) openHistory;

  @override
  State<_SearchHistory> createState() => _SearchHistoryState();
}

class _SearchHistoryState extends State<_SearchHistory> {
  bool get keywordOnly =>
      appdata.settings['searchHistoryDisplayMode'] == 'keywords';

  Future<void> _clear() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Clear Search History'.tl),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: Text('Cancel'.tl),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text('Clear'.tl),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      if (keywordOnly) {
        appdata.clearSearchHistory();
        await appdata.saveData();
      } else {
        await appdata.clearSearchHistoryEntries();
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) context.showMessage(message: error.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final details = keywordOnly
        ? <SearchHistoryEntry>[]
        : appdata.searchHistoryEntries;
    final detailedWords = details.map((entry) => entry.keyword).toSet();
    final items = <(String, SearchHistoryEntry?)>[
      for (final entry in details) (entry.keyword, entry),
      for (final word in appdata.searchHistory)
        if (!detailedWords.contains(word)) (word, null),
    ];
    return SliverList(
      delegate: SliverChildBuilderDelegate((context, index) {
        if (index == 0) {
          final modern = context.modernTheme != null;
          return Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 8),
            child: Row(
              children: [
                if (!modern) ...[
                  const Icon(Icons.history),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Text(
                    'Search History'.tl,
                    style: modern
                        ? Theme.of(context).textTheme.titleMedium
                        : null,
                  ),
                ),
                IconButton(
                  tooltip: keywordOnly
                      ? 'Switch to detailed search history'.tl
                      : 'Switch to keyword search history'.tl,
                  icon: Icon(keywordOnly ? Icons.manage_search : Icons.subject),
                  onPressed: () async {
                    setState(() {
                      appdata.settings['searchHistoryDisplayMode'] = keywordOnly
                          ? 'detailed'
                          : 'keywords';
                    });
                    await appdata.saveData();
                  },
                ),
                IconButton(
                  tooltip: 'Clear'.tl,
                  icon: const Icon(Icons.clear_all),
                  onPressed: _clear,
                ),
              ],
            ),
          );
        }
        final (word, entry) = items[index - 1];
        return buildItem(word, entry);
      }, childCount: items.length + 1),
    ).sliverPaddingHorizontal(16);
  }

  Future<void> _delete(String word, SearchHistoryEntry? entry) async {
    try {
      if (entry == null) {
        appdata.removeSearchHistory(word);
        await appdata.saveData();
      } else {
        await appdata.removeSearchHistoryEntry(entry.identity);
      }
      if (mounted) setState(() {});
    } catch (error) {
      if (mounted) context.showMessage(message: error.toString());
    }
  }

  Widget buildItem(String word, SearchHistoryEntry? entry) {
    final modern = context.modernTheme;
    final text = Theme.of(context).textTheme;
    final colors = context.colorScheme;
    final detailStyle = text.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
    );
    final source = entry == null ? null : findSearchTarget(entry.sourceKey);
    final sourceName =
        entry?.sourceKey == SearchHistoryEntry.aggregatedSourceKey
        ? 'Aggregated Search'.tl
        : source?.name ?? entry?.sourceName ?? entry?.sourceKey;
    final labels = entry == null
        ? <String>[]
        : searchOptionLabels(
            source?.searchPageData.searchOptions ?? [],
            entry.options,
            entry.sourceKey,
          );
    void action(String value) {
      if (value == 'copy') {
        Clipboard.setData(ClipboardData(text: word));
      } else {
        unawaited(_delete(word, entry));
      }
    }

    List<PopupMenuEntry<String>> menuItems(BuildContext context) => [
      for (final (value, icon, label) in const [
        ('copy', Icons.copy, 'Copy'),
        ('delete', Icons.delete_outline, 'Delete'),
      ])
        PopupMenuItem(
          value: value,
          child: Row(
            children: [
              Icon(icon, size: 18),
              const SizedBox(width: 12),
              Text(label.tl),
            ],
          ),
        ),
    ];

    Future<void> showHistoryMenu(Offset globalPosition) async {
      final overlay = Navigator.of(context, rootNavigator: true).overlay!;
      final overlayBox = overlay.context.findRenderObject() as RenderBox;
      final selected = await showMenu<String>(
        context: context,
        useRootNavigator: true,
        position: RelativeRect.fromSize(
          overlayBox.globalToLocal(globalPosition) & Size.zero,
          overlayBox.size,
        ),
        items: menuItems(context),
      );
      if (mounted && selected != null) action(selected);
    }

    return ClickInkWell(
      borderRadius: modern == null
          ? null
          : BorderRadius.circular(modern.controlRadius),
      onTap: () => entry == null
          ? widget.search(word)
          : unawaited(widget.openHistory(entry)),
      onSecondaryTapUp: (details) =>
          unawaited(showHistoryMenu(details.globalPosition)),
      child: Row(
        children: [
          if (modern != null)
            Icon(Icons.history, size: 20, color: colors.onSurfaceVariant),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (modern != null)
                    Text(
                      word,
                      style: text.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    )
                  else
                    Chip(
                      visualDensity: VisualDensity.compact,
                      label: Text(word),
                      labelStyle: text.titleMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  if (entry != null) ...[
                    const SizedBox(height: 4),
                    Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          sourceName!,
                          style: modern == null
                              ? detailStyle
                              : text.labelMedium?.copyWith(
                                  color: colors.primary,
                                ),
                        ),
                        ...labels.map(
                          (label) => Text(
                            label,
                            style: modern == null
                                ? text.bodySmall
                                : detailStyle,
                          ),
                        ),
                        if (entry.sourceKey !=
                            SearchHistoryEntry.aggregatedSourceKey)
                          Text(
                            'Page @page'.tlParams({'page': entry.page}),
                            style: modern == null
                                ? text.labelMedium
                                : detailStyle,
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          PopupMenuButton<String>(
            tooltip: 'More'.tl,
            useRootNavigator: true,
            onSelected: action,
            itemBuilder: menuItems,
          ),
        ],
      ),
    ).paddingBottom(modern == null ? 8 : 4);
  }
}
