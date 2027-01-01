import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/page_jump_target.dart';

import 'search_targets.dart';

enum SearchShortcutKind { author, tag }

class SearchShortcut {
  const SearchShortcut({
    required this.kind,
    required this.sourceKey,
    required this.namespace,
    required this.value,
  });

  final SearchShortcutKind kind;
  final String sourceKey;
  final String namespace;
  final String value;

  bool get isAuthor => kind == SearchShortcutKind.author;

  String get identity =>
      '$sourceKey\u0000${kind.name}\u0000$namespace\u0000$value';

  Map<String, dynamic> toJson() {
    return {
      'kind': kind.name,
      'sourceKey': sourceKey,
      'namespace': namespace,
      'value': value,
    };
  }

  static SearchShortcut? fromJson(dynamic value) {
    if (value is! Map) return null;
    final kindValue = value['kind'];
    final sourceKey = value['sourceKey'];
    final namespace = value['namespace'];
    final shortcutValue = value['value'];
    if (kindValue is! String ||
        sourceKey is! String ||
        namespace is! String ||
        shortcutValue is! String ||
        sourceKey.trim().isEmpty ||
        namespace.trim().isEmpty ||
        shortcutValue.trim().isEmpty) {
      return null;
    }

    final kind = switch (kindValue) {
      'author' => SearchShortcutKind.author,
      'tag' => SearchShortcutKind.tag,
      _ => null,
    };
    if (kind == null) return null;
    return SearchShortcut(
      kind: kind,
      sourceKey: sourceKey.trim(),
      namespace: namespace.trim(),
      value: shortcutValue.trim(),
    );
  }
}

class SearchShortcutManager extends ChangeNotifier {
  SearchShortcutManager._() {
    appdata.settings.addListener(_onSettingsChanged);
  }

  static final instance = SearchShortcutManager._();

  List<SearchShortcut> get all {
    final raw = appdata.settings['searchShortcuts'];
    if (raw is! List) return const [];
    return raw
        .map(SearchShortcut.fromJson)
        .whereType<SearchShortcut>()
        .toList(growable: false);
  }

  bool contains(SearchShortcut shortcut) {
    return all.any((item) => item.identity == shortcut.identity);
  }

  void add(SearchShortcut shortcut) {
    if (contains(shortcut)) return;
    final items = all.toList()..add(shortcut);
    appdata.settings['searchShortcuts'] = items
        .map((item) => item.toJson())
        .toList();
    unawaited(appdata.saveData());
  }

  void remove(SearchShortcut shortcut) {
    final items = all
        .where((item) => item.identity != shortcut.identity)
        .map((item) => item.toJson())
        .toList();
    appdata.settings['searchShortcuts'] = items;
    unawaited(appdata.saveData());
  }

  void toggle(SearchShortcut shortcut) {
    if (contains(shortcut)) {
      remove(shortcut);
    } else {
      add(shortcut);
    }
  }

  void _onSettingsChanged() {
    notifyListeners();
  }
}

PageJumpTarget? resolveSearchShortcut(SearchShortcut shortcut) {
  if (shortcut.sourceKey == localSearchTargetKey) {
    return PageJumpTarget(localSearchTargetKey, 'search', {
      'options': [shortcut.value],
    });
  }
  return ComicSource.find(
    shortcut.sourceKey,
  )?.handleClickTagEvent?.call(shortcut.namespace, shortcut.value);
}

void openSearchShortcut(BuildContext context, SearchShortcut shortcut) {
  final target = resolveSearchShortcut(shortcut);
  if (target == null) {
    context.showMessage(message: 'Search shortcut unavailable'.tl);
    return;
  }
  target.jump(context);
}

void showSearchShortcutMenu({
  required BuildContext context,
  required Offset location,
  required String copyText,
  SearchShortcut? shortcut,
}) {
  final manager = SearchShortcutManager.instance;
  final entries = <MenuEntry>[
    MenuEntry(
      icon: Icons.copy,
      text: 'Copy'.tl,
      onClick: () {
        Clipboard.setData(ClipboardData(text: copyText));
        context.showMessage(message: 'Copied'.tl);
      },
    ),
  ];
  if (shortcut != null) {
    final saved = manager.contains(shortcut);
    entries.add(
      MenuEntry(
        icon: saved ? Icons.bookmark_remove : Icons.bookmark_add,
        text: saved
            ? (shortcut.isAuthor
                  ? 'Unfavorite author'.tl
                  : 'Remove tag shortcut'.tl)
            : (shortcut.isAuthor
                  ? 'Favorite author'.tl
                  : 'Save tag shortcut'.tl),
        onClick: () {
          manager.toggle(shortcut);
          context.showMessage(
            message: saved
                ? 'Search shortcut removed'.tl
                : 'Search shortcut saved'.tl,
          );
        },
      ),
    );
  }
  showMenuX(context, location, entries);
}

class SearchShortcutsSliver extends StatefulWidget {
  const SearchShortcutsSliver({super.key});

  @override
  State<SearchShortcutsSliver> createState() => _SearchShortcutsSliverState();
}

class _SearchShortcutsSliverState extends State<SearchShortcutsSliver> {
  final manager = SearchShortcutManager.instance;

  @override
  void initState() {
    super.initState();
    manager.addListener(_update);
  }

  @override
  void dispose() {
    manager.removeListener(_update);
    super.dispose();
  }

  void _update() {
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final shortcuts = manager.all;
    if (shortcuts.isEmpty) {
      return const SliverToBoxAdapter(child: SizedBox.shrink());
    }

    final modern = context.modernTheme != null;
    final authors = shortcuts
        .where((shortcut) => shortcut.isAuthor)
        .toList(growable: false);
    final tags = shortcuts
        .where((shortcut) => !shortcut.isAuthor)
        .toList(growable: false);
    final children = <Widget>[
      const SizedBox(height: 16),
      ListTile(
        contentPadding: EdgeInsets.zero,
        leading: modern ? null : const Icon(Icons.bookmarks_outlined),
        titleTextStyle: modern ? Theme.of(context).textTheme.titleMedium : null,
        title: Text('Search shortcuts'.tl),
      ),
      if (authors.isNotEmpty) ...[
        _buildSectionTitle('Favorite authors'.tl),
        for (final shortcut in authors) _buildItem(context, shortcut),
      ],
      if (tags.isNotEmpty) ...[
        _buildSectionTitle('Saved tag searches'.tl),
        for (final shortcut in tags) _buildItem(context, shortcut),
      ],
    ];
    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, index) => children[index],
        childCount: children.length,
      ),
    ).sliverPaddingHorizontal(16);
  }

  Widget _buildSectionTitle(String title) {
    return Padding(
      padding: const EdgeInsets.only(top: 8, bottom: 4),
      child: Text(
        title,
        style: context.modernTheme == null
            ? const TextStyle(fontWeight: FontWeight.w600)
            : Theme.of(context).textTheme.labelLarge?.copyWith(
                color: context.colorScheme.onSurfaceVariant,
              ),
      ),
    );
  }

  Widget _buildItem(BuildContext context, SearchShortcut shortcut) {
    final source = ComicSource.find(shortcut.sourceKey);
    final isLocal = shortcut.sourceKey == localSearchTargetKey;
    final sourceName = isLocal
        ? 'Local Comics'.tl
        : source?.name ?? shortcut.sourceKey;
    final subtitle =
        '$sourceName · ${isLocal ? shortcut.namespace.tl : shortcut.namespace}';

    return Builder(
      builder: (itemContext) {
        final modern = itemContext.modernTheme;
        final text = Theme.of(itemContext).textTheme;
        final muted = itemContext.colorScheme.onSurfaceVariant;

        void showShortcutMenu([Offset? position]) {
          final renderBox = itemContext.findRenderObject() as RenderBox;
          final offset = renderBox.localToGlobal(Offset.zero);
          final location =
              position ??
              Offset(
                offset.dx + renderBox.size.width / 2 - 121,
                offset.dy + renderBox.size.height - 8,
              );
          showSearchShortcutMenu(
            context: itemContext,
            location: location,
            copyText: shortcut.value,
            shortcut: shortcut,
          );
        }

        return ClickInkWell(
          borderRadius: modern == null
              ? null
              : BorderRadius.circular(modern.controlRadius),
          onTap: () => openSearchShortcut(itemContext, shortcut),
          onLongPress: () => showShortcutMenu(),
          onSecondaryTapUp: (details) =>
              showShortcutMenu(details.globalPosition),
          child: ListTile(
            contentPadding: EdgeInsets.zero,
            minLeadingWidth: modern == null ? null : 20,
            horizontalTitleGap: modern == null ? null : 12,
            titleTextStyle: modern == null ? null : text.titleSmall,
            subtitleTextStyle: modern == null
                ? null
                : text.bodySmall?.copyWith(color: muted),
            leading: Icon(
              shortcut.isAuthor ? Icons.person_outline : Icons.label_outline,
              size: modern == null ? null : 20,
              color: modern == null ? null : muted,
            ),
            title: Text(
              shortcut.value,
              maxLines: modern == null ? 1 : 2,
              overflow: TextOverflow.ellipsis,
            ),
            subtitle: Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        );
      },
    );
  }
}
