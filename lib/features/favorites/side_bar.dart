import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites_constants.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/routing/settings.dart';

abstract interface class FolderList {
  void update();

  void updateFolders();
}

class FavoritesFolderSidebar extends StatefulWidget {
  const FavoritesFolderSidebar({
    super.key,
    required this.selectedFolder,
    required this.isNetworkSelected,
    required this.onFolderSelected,
    this.onFolderListReady,
    this.controller,
    this.onSelected,
    this.withAppbar = false,
  });

  final String? selectedFolder;

  final bool isNetworkSelected;

  final void Function(bool isNetwork, String? folder) onFolderSelected;

  final ValueChanged<FolderList>? onFolderListReady;

  final ScrollController? controller;

  final VoidCallback? onSelected;

  final bool withAppbar;

  @override
  State<FavoritesFolderSidebar> createState() => _FavoritesFolderSidebarState();
}

class _FavoritesFolderSidebarState extends State<FavoritesFolderSidebar>
    implements FolderList {
  var folders = <FavoriteFolder>[];
  final _collapsed = <String>{};
  var _showSearch = false;
  var _folderQuery = '';

  var networkFolders = <String>[];

  void findNetworkFolders() {
    networkFolders = (appdata.settings['favorites'] as List)
        .whereType<String>()
        .toSet()
        .where((key) => getFavoriteDataOrNull(key) != null)
        .toList();
  }

  @override
  void initState() {
    widget.onFolderListReady?.call(this);
    folders = LocalFavoritesManager().folders;
    findNetworkFolders();
    appdata.settings.addListener(updateFolders);
    LocalFavoritesManager().addListener(updateFolders);
    super.initState();
  }

  @override
  void didUpdateWidget(covariant FavoritesFolderSidebar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.isNetworkSelected ||
        widget.selectedFolder == oldWidget.selectedFolder) {
      return;
    }
    for (final folder in folders) {
      if (folder.name == widget.selectedFolder) {
        _collapsed.remove(folder.parentId);
        break;
      }
    }
  }

  @override
  void dispose() {
    super.dispose();
    appdata.settings.removeListener(updateFolders);
    LocalFavoritesManager().removeListener(updateFolders);
  }

  @override
  Widget build(BuildContext context) {
    final modern = context.modernTheme != null;
    final favoriteParents = {for (final folder in folders) ?folder.parentId};
    final hasQuery = _folderQuery.trim().isNotEmpty;
    final visibleFolders = folders.where((folder) {
      return hasQuery
          ? folder.matchesPath(_folderQuery)
          : !_collapsed.contains(folder.parentId);
    }).toList();
    return Container(
      width: double.infinity,
      height: double.infinity,
      decoration: BoxDecoration(
        border: modern && widget.withAppbar
            ? null
            : Border(
                right: BorderSide(
                  color: context.colorScheme.outlineVariant,
                  width: 0.6,
                ),
              ),
      ),
      child: Column(
        children: [
          if (widget.withAppbar)
            SizedBox(
              height: 56,
              child: Row(
                children: [
                  const SizedBox(width: 8),
                  const CloseButton(),
                  const SizedBox(width: 8),
                  Text(
                    "Folders".tl,
                    style: modern
                        ? Theme.of(context).textTheme.titleMedium
                        : ts.s18,
                  ),
                ],
              ),
            ).paddingTop(context.padding.top),
          Expanded(
            child: ListView.builder(
              controller: widget.controller,
              physics: widget.controller == null
                  ? null
                  : const AlwaysScrollableScrollPhysics(),
              padding: widget.withAppbar
                  ? EdgeInsets.zero
                  : EdgeInsets.only(
                      top: context.padding.top,
                      bottom: modern
                          ? NavigationInsets.of(context).bottom +
                                context.padding.bottom
                          : 0,
                    ),
              itemCount:
                  visibleFolders.length +
                  networkFolders.length +
                  3 +
                  (_showSearch ? 1 : 0),
              itemBuilder: (context, index) {
                if (index == 0) {
                  return buildLocalTitle();
                }
                index--;
                if (_showSearch) {
                  if (index == 0) {
                    return FavoriteFolderSearchField(
                      autofocus: true,
                      onChanged: (query) =>
                          setState(() => _folderQuery = query),
                    );
                  }
                  index--;
                }
                if (index == 0) {
                  return buildLocalFolder(localAllFolderLabel);
                }
                index--;
                if (index < visibleFolders.length) {
                  final folder = visibleFolders[index];
                  return buildLocalFolder(
                    folder.name,
                    displayName: hasQuery ? folder.path : folder.name,
                    isChild: folder.parentId != null && !hasQuery,
                    expandableId:
                        !hasQuery && favoriteParents.contains(folder.id)
                        ? folder.id
                        : null,
                  );
                }
                index -= visibleFolders.length;
                if (index == 0) {
                  return buildNetworkTitle();
                }
                index--;
                return buildNetworkFolder(networkFolders[index]);
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget buildLocalTitle() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          Icon(
            Icons.local_activity,
            color: context.modernTheme == null
                ? context.colorScheme.secondary
                : context.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Text("Local".tl, style: _sectionStyle),
          const Spacer(),
          IconButton(
            tooltip: 'Search folders'.tl,
            icon: Icon(_showSearch ? Icons.close : Icons.search),
            onPressed: () => setState(() {
              _showSearch = !_showSearch;
              _folderQuery = '';
            }),
          ),
          MenuButton(
            entries: [
              MenuEntry(
                icon: Icons.add,
                text: 'Create Folder'.tl,
                onClick: newFolder,
              ),
              MenuEntry(
                icon: Icons.reorder,
                text: 'Sort'.tl,
                onClick: sortFolders,
              ),
            ],
          ),
        ],
      ).paddingHorizontal(16),
    );
  }

  Widget buildNetworkTitle() {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 12),
      margin: const EdgeInsets.only(top: 8),
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(
            color: context.colorScheme.outlineVariant,
            width: 0.6,
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.cloud,
            color: context.modernTheme == null
                ? context.colorScheme.secondary
                : context.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Text("Network".tl, style: _sectionStyle),
          const Spacer(),
          IconButton(
            tooltip: 'Settings'.tl,
            icon: const Icon(Icons.settings),
            onPressed: () {
              showPopUpWidget(App.rootContext, setFavoritesPagesWidget());
            },
          ),
        ],
      ).paddingHorizontal(16),
    );
  }

  TextStyle? get _sectionStyle => context.modernTheme == null
      ? null
      : TextStyle(
          color: context.colorScheme.onSurfaceVariant,
          fontSize: 13,
          fontWeight: FontWeight.w600,
        );

  Widget _folderTile({
    required String name,
    required bool isSelected,
    required double height,
    required Widget child,
    bool isChild = false,
    bool network = false,
  }) {
    final colors = context.colorScheme;
    final modern = context.modernTheme;
    void select() {
      if (isSelected) {
        if (modern != null) widget.onSelected?.call();
        return;
      }
      widget.onFolderSelected(network, name);
      widget.onSelected?.call();
    }

    final indent = isChild ? 16.0 : 0.0;
    if (modern == null) {
      return ClickInkWell(
        onTap: select,
        child: Container(
          height: height,
          alignment: Alignment.centerLeft,
          padding: EdgeInsets.only(left: 16 + indent),
          decoration: BoxDecoration(
            color: isSelected ? colors.primaryContainer.toOpacity(0.36) : null,
            border: Border(
              left: BorderSide(
                color: isSelected ? colors.primary : Colors.transparent,
                width: 2,
              ),
            ),
          ),
          child: child,
        ),
      );
    }

    final radius = BorderRadius.circular(modern.controlRadius);
    return Semantics(
      selected: isSelected,
      button: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        child: ModernPress(
          child: AnimatedContainer(
            duration: AnimationPolicy.durationOf(context, ModernTheme.feedback),
            curve: ModernTheme.ease,
            height: height - 4,
            decoration: BoxDecoration(
              color: colors.primaryContainer.withValues(
                alpha: isSelected ? 1 : 0,
              ),
              borderRadius: radius,
            ),
            child: Material(
              type: MaterialType.transparency,
              child: ClickInkWell(
                onTap: select,
                borderRadius: radius,
                child: Padding(
                  padding: EdgeInsetsDirectional.only(start: 10 + indent),
                  child: Row(
                    children: [
                      Icon(
                        network
                            ? Icons.cloud_outlined
                            : isChild
                            ? Icons.subdirectory_arrow_right
                            : name == localAllFolderLabel
                            ? Icons.collections_bookmark_outlined
                            : isSelected
                            ? Icons.folder_open
                            : Icons.folder_outlined,
                        size: 18,
                        color: isSelected
                            ? colors.onPrimaryContainer
                            : colors.onSurfaceVariant,
                      ),
                      const SizedBox(width: 8),
                      Expanded(child: child),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget buildLocalFolder(
    String name, {
    String? displayName,
    bool isChild = false,
    String? expandableId,
  }) {
    final isSelected = widget.isNetworkSelected
        ? name == localAllFolderLabel &&
              !networkFolders.contains(widget.selectedFolder)
        : name == widget.selectedFolder;
    int count = 0;
    if (name == localAllFolderLabel) {
      count = LocalFavoritesManager().totalComics;
    } else {
      count = LocalFavoritesManager().folderComics(name);
    }
    var folderName = name == localAllFolderLabel
        ? "All".tl
        : displayName ?? name;
    final modern = context.modernTheme;
    final fontSize = DefaultTextStyle.of(context).style.fontSize ?? 14;
    final rowHeight = FavoriteFolderTitle.rowHeight(
      context,
      fontSize: fontSize,
      minimum: 50,
    );
    return _folderTile(
      name: name,
      isSelected: isSelected,
      isChild: isChild,
      height: rowHeight,
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: folderName,
              child: DefaultTextStyle.merge(
                style: modern != null && isSelected
                    ? TextStyle(
                        color: context.colorScheme.onPrimaryContainer,
                        fontWeight: FontWeight.w600,
                      )
                    : null,
                child: FavoriteFolderTitle(folderName, fontSize: fontSize),
              ),
            ),
          ),
          if (expandableId != null)
            IconButton(
              padding: EdgeInsets.zero,
              constraints: const BoxConstraints.tightFor(width: 32, height: 42),
              tooltip:
                  (_collapsed.contains(expandableId) ? 'Expand' : 'Collapse')
                      .tl,
              icon: modern == null
                  ? Icon(
                      _collapsed.contains(expandableId)
                          ? Icons.chevron_right
                          : Icons.expand_more,
                    )
                  : AnimatedRotation(
                      turns: _collapsed.contains(expandableId) ? 0 : .25,
                      duration: AnimationPolicy.durationOf(
                        context,
                        ModernTheme.feedback,
                      ),
                      curve: ModernTheme.ease,
                      child: const Icon(Icons.chevron_right),
                    ),
              onPressed: () => setState(() {
                if (!_collapsed.remove(expandableId)) {
                  _collapsed.add(expandableId);
                }
              }),
            ),
          Container(
            margin: EdgeInsets.only(right: modern == null ? 8 : 2),
            padding: EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            decoration: BoxDecoration(
              color: modern == null
                  ? context.colorScheme.surfaceContainer
                  : isSelected
                  ? context.colorScheme.surfaceContainerLow
                  : null,
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(
              count.toString(),
              style: modern == null
                  ? null
                  : TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: isSelected
                          ? context.colorScheme.primary
                          : context.colorScheme.onSurfaceVariant,
                    ),
            ),
          ),
        ],
      ),
    );
  }

  Widget buildNetworkFolder(String key) {
    final data = getEnabledNetworkFavoriteData(key);
    if (data == null) {
      return const SizedBox();
    }
    final modern = context.modernTheme;
    final isSelected = key == widget.selectedFolder && widget.isNetworkSelected;
    return _folderTile(
      name: key,
      network: true,
      isSelected: isSelected,
      height: modern == null
          ? 42
          : FavoriteFolderTitle.rowHeight(
              context,
              fontSize: DefaultTextStyle.of(context).style.fontSize ?? 14,
              minimum: 50,
            ),
      child: Text(
        data.title,
        maxLines: modern == null ? null : 2,
        overflow: modern == null ? null : TextOverflow.ellipsis,
        style: modern != null && isSelected
            ? TextStyle(
                color: context.colorScheme.onPrimaryContainer,
                fontWeight: FontWeight.w600,
              )
            : null,
      ),
    );
  }

  @override
  void update() {
    if (!mounted) return;
    setState(() {});
  }

  @override
  void updateFolders() {
    if (!mounted) return;
    setState(() {
      folders = LocalFavoritesManager().folders;
      findNetworkFolders();
    });
  }
}
