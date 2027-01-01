import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/gesture.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/pop_up_widget.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorite_folder_title.dart';
import 'package:venera_plus/features/favorites/favorites_constants.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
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
    this.onSelected,
    this.withAppbar = false,
  });

  final String? selectedFolder;

  final bool isNetworkSelected;

  final void Function(bool isNetwork, String? folder) onFolderSelected;

  final ValueChanged<FolderList>? onFolderListReady;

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
        border: Border(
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
                  Text("Folders".tl, style: ts.s18),
                ],
              ),
            ).paddingTop(context.padding.top),
          Expanded(
            child: ListView.builder(
              padding: widget.withAppbar
                  ? EdgeInsets.zero
                  : EdgeInsets.only(top: context.padding.top),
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

  BoxDecoration _folderDecoration(bool isSelected) {
    final colors = context.colorScheme;
    final modern = context.modernTheme;
    if (modern != null) {
      return BoxDecoration(
        color: isSelected ? colors.primaryContainer : null,
        borderRadius: BorderRadius.circular(modern.controlRadius),
      );
    }
    return BoxDecoration(
      color: isSelected ? colors.primaryContainer.toOpacity(0.36) : null,
      border: Border(
        left: BorderSide(
          color: isSelected ? colors.primary : Colors.transparent,
          width: 2,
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
    return ClickInkWell(
      onTap: () {
        if (isSelected) {
          return;
        }
        widget.onFolderSelected(false, name);
        widget.onSelected?.call();
      },
      child: Container(
        height: modern == null ? rowHeight : rowHeight - 4,
        margin: modern == null
            ? null
            : const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        alignment: Alignment.centerLeft,
        decoration: _folderDecoration(isSelected),
        padding: EdgeInsets.only(
          left: (modern == null ? 16.0 : 10.0) + (isChild ? 16 : 0),
        ),
        child: Row(
          children: [
            Expanded(
              child: Tooltip(
                message: folderName,
                child: DefaultTextStyle.merge(
                  style: modern != null && isSelected
                      ? TextStyle(
                          color: context.colorScheme.primary,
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
                constraints: const BoxConstraints.tightFor(
                  width: 32,
                  height: 42,
                ),
                tooltip:
                    (_collapsed.contains(expandableId) ? 'Expand' : 'Collapse')
                        .tl,
                icon: Icon(
                  _collapsed.contains(expandableId)
                      ? Icons.chevron_right
                      : Icons.expand_more,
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
    return ClickInkWell(
      onTap: () {
        if (isSelected) {
          return;
        }
        widget.onFolderSelected(true, key);
        widget.onSelected?.call();
      },
      child: Container(
        height: modern == null ? 42 : 38,
        margin: modern == null
            ? null
            : const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        alignment: Alignment.centerLeft,
        decoration: _folderDecoration(isSelected),
        padding: EdgeInsets.only(left: modern == null ? 16 : 10),
        child: Text(
          data.title,
          style: modern != null && isSelected
              ? TextStyle(
                  color: context.colorScheme.primary,
                  fontWeight: FontWeight.w600,
                )
              : null,
        ),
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
