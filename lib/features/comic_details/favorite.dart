import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shimmer_animation/shimmer_animation.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/loading.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/favorites/favorites.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/comic_type.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/log.dart';
import 'package:venera_plus/foundation/res.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/network/cache.dart';

/// 由当前详情页持有。面板重开后，前一个面板的请求仍更新同一份收藏状态。
class NetworkFavoriteState extends ChangeNotifier {
  NetworkFavoriteState(this.cid, this.type, this.isFavorite, this.source)
    : _session = source?.readingSession;

  final String cid;
  final ComicType type;
  final ComicSource? source;
  final ComicSourceSession? _session;
  bool get isCurrent =>
      identical(source, type.comicSource) && _session == source?.readingSession;
  bool? isFavorite;
  final _pending = <String?>{};
  final _selected = <String>{};
  int revision = 0;
  bool get hasPendingChanges => _pending.isNotEmpty;
  Future<Res<Map<String, String>>>? _loadingFolders;

  /// 详情与面板只共享同一次收藏变更后的查询。迟到的旧查询不能清掉新请求。
  Future<Res<Map<String, String>>> loadFolders() {
    final before = revision;
    return _loadingFolders ??= _loadFolders(before).whenComplete(() {
      if (revision == before) _loadingFolders = null;
    });
  }

  Future<Res<Map<String, String>>> _loadFolders(int before) async {
    try {
      final result = await source!.favoriteData!.loadFolders!(cid);
      final added = result.subData;
      if (result.success && added is List && revision == before && isCurrent) {
        final selected = List<String>.from(added);
        _selected
          ..clear()
          ..addAll(selected);
        isFavorite = _selected.isNotEmpty;
        notifyListeners();
      }
      return result;
    } catch (error, stack) {
      Log.warning('Comic favorites', '$error\n$stack');
      return Res.error(error.toString());
    }
  }

  void updateFavorite(bool value) {
    if (isFavorite == value) return;
    isFavorite = value;
    notifyListeners();
  }

  bool _begin(String? folder) {
    if (!_pending.add(folder)) return false;
    notifyListeners();
    return true;
  }

  void _finish(String? folder, bool adding, bool success) {
    _pending.remove(folder);
    if (success) {
      revision++;
      _loadingFolders = null;
      if (folder == null) {
        isFavorite = adding;
      } else {
        if (adding) {
          if (source!.favoriteData!.singleFolderForSingleComic) {
            _selected.clear();
          }
          _selected.add(folder);
        } else {
          _selected.remove(folder);
        }
        isFavorite = _selected.isNotEmpty;
      }
    }
    notifyListeners();
  }
}

class ComicFavoritePanel extends StatefulWidget {
  const ComicFavoritePanel({
    super.key,
    this.scrollController,
    required this.cid,
    required this.type,
    required this.isFavorite,
    this.networkState,
    required this.onFavorite,
    required this.favoriteItem,
    this.updateSnapshot,
    this.allowNetwork = true,
  });

  final String cid;

  final ScrollController? scrollController;

  final ComicType type;

  /// whether the comic is in the network favorite list
  ///
  /// if null, the comic source does not support favorite or support multiple favorite lists
  final bool? isFavorite;
  final NetworkFavoriteState? networkState;

  final void Function(bool?, bool?) onFavorite;

  final FavoriteItem favoriteItem;

  final ComicUpdateSnapshot? updateSnapshot;
  final bool allowNetwork;

  @override
  State<ComicFavoritePanel> createState() => _FavoritePanelState();
}

class _FavoritePanelState extends State<ComicFavoritePanel>
    with SingleTickerProviderStateMixin {
  ComicSource? networkSource;
  late final networkState =
      widget.networkState ??
      NetworkFavoriteState(
        widget.cid,
        widget.type,
        widget.isFavorite,
        networkSource,
      );

  late List<FavoriteFolder> localFolders;

  late List<String> added;

  @override
  void initState() {
    final source = widget.allowNetwork ? widget.type.comicSource : null;
    if (source != null && source.favoriteData != null && source.isLogged) {
      networkSource = source;
    }
    localFolders = LocalFavoritesManager().folders;
    added = LocalFavoritesManager().find(widget.cid, widget.type);
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    final panelColor = context.modernTheme == null
        ? null
        : context.colorScheme.surfaceContainerLow;
    return Scaffold(
      backgroundColor: panelColor,
      appBar: Appbar(title: Text("Favorite".tl), backgroundColor: panelColor),
      body: _FavoriteList(
        scrollController: widget.scrollController,
        cid: widget.cid,
        type: widget.type,
        networkState: networkState,
        onFavorite: widget.onFavorite,
        favoriteItem: widget.favoriteItem,
        updateSnapshot: widget.updateSnapshot,
        networkSource: networkSource,
        localFolders: localFolders,
        added: added,
      ),
    );
  }
}

class _FavoriteList extends StatefulWidget {
  const _FavoriteList({
    required this.scrollController,
    required this.cid,
    required this.type,
    required this.networkState,
    required this.onFavorite,
    required this.favoriteItem,
    this.updateSnapshot,
    required this.networkSource,
    required this.localFolders,
    required this.added,
  });

  final ScrollController? scrollController;
  final String cid;
  final ComicType type;
  final NetworkFavoriteState networkState;
  final void Function(bool?, bool?) onFavorite;
  final FavoriteItem favoriteItem;
  final ComicUpdateSnapshot? updateSnapshot;
  final ComicSource? networkSource;
  final List<FavoriteFolder> localFolders;
  final List<String> added;

  @override
  State<_FavoriteList> createState() => _FavoriteListState();
}

class _FavoriteListState extends State<_FavoriteList> {
  @override
  Widget build(BuildContext context) {
    final localFavoritesFirst = appdata.settings['localFavoritesFirst'] ?? true;

    final localSection = _LocalSection(
      cid: widget.cid,
      type: widget.type,
      favoriteItem: widget.favoriteItem,
      updateSnapshot: widget.updateSnapshot,
      localFolders: widget.localFolders,
      added: widget.added,
      onFavorite: (local) {
        widget.onFavorite(local, null);
      },
    );

    final source = widget.networkSource;
    final onFavorite = widget.onFavorite;
    final networkSection = source != null
        ? _NetworkSection(
            cid: widget.cid,
            comicSource: source,
            networkState: widget.networkState,
            onFavorite: (network) => onFavorite(null, network),
          )
        : null;

    final divider = Container(
      height: 1,
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: context.colorScheme.outlineVariant.withValues(alpha: 0.3),
    );

    return ListView(
      controller: widget.scrollController,
      children: [
        if (localFavoritesFirst) ...[
          localSection,
          if (networkSection != null) ...[divider, networkSection],
        ] else ...[
          if (networkSection != null) ...[networkSection, divider],
          localSection,
        ],
      ],
    );
  }
}

class _NetworkSection extends StatefulWidget {
  const _NetworkSection({
    required this.cid,
    required this.comicSource,
    required this.networkState,
    required this.onFavorite,
  });

  final String cid;
  final ComicSource comicSource;
  final NetworkFavoriteState networkState;
  final void Function(bool) onFavorite;

  @override
  State<_NetworkSection> createState() => _NetworkSectionState();
}

class _NetworkSectionState extends State<_NetworkSection> {
  Map<String, String>? folders;
  Set<String> get addedFolders => widget.networkState._selected;
  var isLoadingFolders = false;
  String? folderLoadError;
  ModalRoute<dynamic>? _route;
  late List<double> _skeletonWidths;

  @override
  void initState() {
    super.initState();
    widget.networkState.addListener(_onChanged);
    _skeletonWidths = List.generate(
      3,
      (_) => 0.3 + math.Random().nextDouble() * 0.5,
    );
    if (widget.comicSource.favoriteData!.loadFolders != null) {
      loadFolders();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
  }

  void _onChanged() {
    if (mounted && _route?.isActive == true) setState(() {});
  }

  void _closeStalePanel() {
    if (!mounted || _route?.isCurrent != true || !context.canPop()) return;
    context.pop();
    App.rootContext.showMessage(
      message: 'Comic source changed during loading.'.tl,
    );
  }

  @override
  void dispose() {
    widget.networkState.removeListener(_onChanged);
    super.dispose();
  }

  void loadFolders() async {
    if (!mounted || isLoadingFolders) return;
    final state = widget.networkState;
    if (!state.isCurrent) {
      _closeStalePanel();
      return;
    }
    // 重开的面板可能只是在等待上一次查询，旧请求不能替它关闭路由。
    final startedHere = state._loadingFolders == null;
    setState(() {
      isLoadingFolders = true;
      folderLoadError = null;
    });
    final res = await state.loadFolders();
    if (!mounted || _route?.isActive != true) return;
    if (!state.isCurrent) {
      setState(() => isLoadingFolders = false);
      if (startedHere) _closeStalePanel();
      return;
    }
    setState(() {
      isLoadingFolders = false;
      if (res.error) {
        folderLoadError = res.errorMessage ?? 'Error'.tl;
        return;
      }
      folders = res.data;
    });
  }

  Widget _buildLoadingSkeleton() {
    final modern = context.modernTheme != null;
    final fill = modern
        ? context.colorScheme.surfaceContainer
        : context.colorScheme.surfaceContainerLow;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            "Network Favorites".tl,
            style: ts.s14.copyWith(
              fontWeight: FontWeight.w600,
              color: context.colorScheme.primary,
            ),
          ),
        ),
        Shimmer(
          enabled: !modern || !AnimationPolicy.reduceMotionOf(context),
          child: Column(
            children: List.generate(3, (index) {
              return ListTile(
                title: Container(
                  height: 20,
                  width: double.infinity,
                  margin: const EdgeInsets.only(right: 16),
                  child: FractionallySizedBox(
                    widthFactor: _skeletonWidths[index],
                    alignment: Alignment.centerLeft,
                    child: Container(
                      decoration: BoxDecoration(
                        color: fill,
                        borderRadius: BorderRadius.circular(4),
                      ),
                    ),
                  ),
                ),
                trailing: Container(
                  height: 28,
                  width: 60 + (index * 2),
                  decoration: BoxDecoration(
                    color: fill,
                    borderRadius: BorderRadius.circular(12),
                  ),
                ),
              );
            }),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.networkState.isCurrent) {
      return ListTile(
        title: Text('Network Favorites'.tl),
        subtitle: Text('Comic source changed during loading.'.tl),
        trailing: TextButton(
          onPressed: _closeStalePanel,
          child: Text(MaterialLocalizations.of(context).closeButtonLabel),
        ),
      );
    }
    if (isLoadingFolders) {
      return _buildLoadingSkeleton();
    }

    bool isMultiFolder = widget.comicSource.favoriteData!.loadFolders != null;

    if (isMultiFolder) {
      return _buildMultiFolder();
    } else {
      return _buildSingleFolder();
    }
  }

  bool _canToggle(String? folderId) {
    final state = widget.networkState;
    if (state._pending.contains(folderId)) return false;
    if (folderId == null ||
        !widget.comicSource.favoriteData!.singleFolderForSingleComic) {
      return true;
    }
    return state._pending.isEmpty &&
        (addedFolders.isEmpty || addedFolders.contains(folderId));
  }

  Future<void> _toggleFavorite({
    required bool expectedAdded,
    String? folderId,
  }) async {
    if (!mounted) return;
    final state = widget.networkState;
    final route = _route;
    if (!state.isCurrent) {
      _closeStalePanel();
      return;
    }
    // 请求可能在下一帧前完成，旧按钮或行不能反向提交刚完成的操作。
    final isAdded = folderId == null
        ? state.isFavorite ?? false
        : addedFolders.contains(folderId);
    if (route == null ||
        !route.isCurrent ||
        isAdded != expectedAdded ||
        !_canToggle(folderId) ||
        !state._begin(folderId)) {
      return;
    }
    final onFavorite = widget.onFavorite;
    Res<bool> res;
    try {
      res = await widget.comicSource.favoriteData!.addOrDelFavorite!(
        widget.cid,
        folderId ?? '',
        !isAdded,
        null,
      );
    } catch (error) {
      res = Res.error(error.toString());
    }

    if (!state.isCurrent) {
      // 即使发起操作的面板已关闭，也要清掉同一状态上共享的等待标记。
      state._finish(folderId, !isAdded, false);
      _closeStalePanel();
      return;
    }
    state._finish(folderId, !isAdded, res.success);
    if (res.success) {
      NetworkCacheManager().clear();
      onFavorite(state.isFavorite!);
    }
    if (!mounted || !route.isCurrent) return;
    if (res.error) {
      context.showMessage(message: res.errorMessage ?? 'Error'.tl);
      return;
    }
    if (folderId == null) {
      App.rootContext.showMessage(message: isAdded ? "Removed".tl : "Added".tl);
    } else {
      context.showMessage(message: "Success".tl);
    }
    if (appdata.settings['autoCloseFavoritePanel'] ?? false) {
      context.pop();
    }
  }

  Widget _buildSingleFolder() {
    final isFavorite = widget.networkState.isFavorite ?? false;
    final busy = !_canToggle(null);
    void toggle() => _toggleFavorite(expectedAdded: isFavorite);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            "Network Favorites".tl,
            style: ts.s14.copyWith(
              fontWeight: FontWeight.w600,
              color: context.colorScheme.primary,
            ),
          ),
        ),
        ListTile(
          onTap: busy ? null : toggle,
          title: Row(
            children: [
              Flexible(
                child: Text(
                  "Network Favorites".tl,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (isFavorite) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: context.colorScheme.primaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Text("Added".tl, style: ts.s12),
                ),
              ],
            ],
          ),
          trailing: busy
              ? const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : _HoverButton(isFavorite: isFavorite, onTap: toggle),
        ),
      ],
    );
  }

  Widget _buildMultiFolder() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            "Network Favorites".tl,
            style: ts.s14.copyWith(
              fontWeight: FontWeight.w600,
              color: context.colorScheme.primary,
            ),
          ),
        ),
        if (folderLoadError case final error?)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            child: NetworkError(
              message: error,
              retry: loadFolders,
              withAppbar: false,
            ),
          )
        else if (folders?.isEmpty == true)
          ListTile(title: Text("No folders available".tl))
        else
          ...?folders?.entries.map((entry) {
            var name = entry.value;
            var id = entry.key;
            final isAdded = addedFolders.contains(id);
            final enabled = _canToggle(id);
            void toggle() =>
                _toggleFavorite(expectedAdded: isAdded, folderId: id);

            return ListTile(
              onTap: enabled ? toggle : null,
              title: Row(
                children: [
                  Flexible(
                    child: Text(
                      name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  if (isAdded) ...[
                    const SizedBox(width: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: context.colorScheme.primaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text("Added".tl, style: ts.s12),
                    ),
                  ],
                ],
              ),
              trailing: widget.networkState._pending.contains(id)
                  ? const SizedBox(
                      width: 20,
                      height: 20,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : _HoverButton(
                      isFavorite: isAdded,
                      enabled: enabled,
                      onTap: toggle,
                    ),
            );
          }),
      ],
    );
  }
}

class _LocalSection extends StatefulWidget {
  const _LocalSection({
    required this.cid,
    required this.type,
    required this.favoriteItem,
    this.updateSnapshot,
    required this.localFolders,
    required this.added,
    required this.onFavorite,
  });

  final String cid;
  final ComicType type;
  final FavoriteItem favoriteItem;
  final ComicUpdateSnapshot? updateSnapshot;
  final List<FavoriteFolder> localFolders;
  final List<String> added;
  final void Function(bool) onFavorite;

  @override
  State<_LocalSection> createState() => _LocalSectionState();
}

class _LocalSectionState extends State<_LocalSection> {
  late List<FavoriteFolder> localFolders;
  late Set<String> localAdded;
  var folderQuery = '';

  @override
  void initState() {
    super.initState();
    localFolders = widget.localFolders;
    localAdded = widget.added.toSet();
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Text(
            "Local Favorites".tl,
            style: ts.s14.copyWith(
              fontWeight: FontWeight.w600,
              color: context.colorScheme.primary,
            ),
          ),
        ),
        if (localFolders.isNotEmpty)
          FavoriteFolderSearchField(
            onChanged: (value) => setState(() => folderQuery = value),
          ),
        ...localFolders.where((folder) => folder.matchesPath(folderQuery)).map((
          folder,
        ) {
          final isAdded = localAdded.contains(folder.name);

          return ListTile(
            title: Row(
              children: [
                Flexible(child: Text(folder.path)),
                const SizedBox(width: 8),
                if (isAdded)
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: context.colorScheme.primaryContainer,
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Text("Added".tl, style: ts.s12),
                  ),
              ],
            ),
            trailing: _HoverButton(
              isFavorite: isAdded,
              onTap: () {
                final manager = LocalFavoritesManager();
                final name = manager.getFolderNameById(folder.id);
                if (name == null) {
                  context.showMessage(
                    message: 'Favorite folder no longer exists'.tl,
                  );
                  setState(() => localFolders = manager.folders);
                  return;
                }
                if (isAdded) {
                  manager.deleteComicWithId(name, widget.cid, widget.type);
                  setState(() {
                    localAdded.remove(folder.name);
                  });
                  widget.onFavorite(localAdded.isNotEmpty);
                } else {
                  manager.addComic(
                    name,
                    widget.favoriteItem,
                    null,
                    widget.updateSnapshot,
                  );
                  setState(() {
                    localAdded.add(folder.name);
                  });
                  widget.onFavorite(true);
                }
                if (appdata.settings['autoCloseFavoritePanel'] ?? false) {
                  context.pop();
                }
              },
            ),
          );
        }),
        // New folder button
        ListTile(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.add, size: 20),
              const SizedBox(width: 4),
              Text("New Folder".tl),
            ],
          ),
          onTap: () {
            newFolder().then((_) {
              if (!mounted) return;
              setState(() {
                localFolders = LocalFavoritesManager().folders;
              });
            });
          },
        ),
      ],
    );
  }
}

class _HoverButton extends StatefulWidget {
  const _HoverButton({
    required this.isFavorite,
    required this.onTap,
    this.enabled = true,
  });

  final bool isFavorite;
  final VoidCallback onTap;
  final bool enabled;

  @override
  State<_HoverButton> createState() => _HoverButtonState();
}

class _HoverButtonState extends State<_HoverButton> {
  bool isHovered = false;

  @override
  Widget build(BuildContext context) {
    if (context.modernTheme != null) {
      final colors = context.colorScheme;
      return TextButton(
        onPressed: widget.enabled ? widget.onTap : null,
        style: TextButton.styleFrom(
          backgroundColor: widget.isFavorite
              ? colors.surfaceContainer
              : colors.primaryContainer,
          foregroundColor: widget.isFavorite
              ? colors.error
              : colors.onPrimaryContainer,
          minimumSize: const Size(64, 36),
        ).copyWith(overlayColor: context.modernTheme?.buttonOverlay),
        child: Text(widget.isFavorite ? 'Remove'.tl : 'Add'.tl),
      );
    }
    final removeColor = context.colorScheme.error;
    final removeHoverColor = Color.lerp(removeColor, Colors.black, 0.2)!;
    final addColor = context.colorScheme.primary;
    final addHoverColor = Color.lerp(addColor, Colors.black, 0.2)!;

    return MouseRegion(
      onEnter: widget.enabled ? (_) => setState(() => isHovered = true) : null,
      onExit: widget.enabled ? (_) => setState(() => isHovered = false) : null,
      child: GestureDetector(
        onTap: widget.enabled ? widget.onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
          decoration: BoxDecoration(
            color: widget.enabled
                ? (widget.isFavorite
                      ? (isHovered ? removeHoverColor : removeColor)
                      : (isHovered ? addHoverColor : addColor))
                : context.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Text(
            widget.isFavorite ? "Remove".tl : "Add".tl,
            style: ts.s12.copyWith(
              color: widget.enabled
                  ? context.colorScheme.onPrimary
                  : context.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );
  }
}
