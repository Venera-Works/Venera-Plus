import 'dart:math';

import 'package:flutter/material.dart';
import 'package:venera_plus/components/side_bar.dart';
import 'package:venera_plus/foundation/animation_policy.dart';
import 'package:venera_plus/foundation/app.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/features/favorites/favorite_actions.dart';
import 'package:venera_plus/features/favorites/favorites_manager.dart';
import 'package:venera_plus/foundation/widget_utils.dart';
import 'package:venera_plus/features/favorites/favorites_constants.dart';
import 'package:venera_plus/features/favorites/local_favorites_page.dart';
import 'package:venera_plus/features/favorites/network_favorites_page.dart';
import 'package:venera_plus/features/favorites/side_bar.dart';

const _kLeftBarWidth = 256.0;

class FavoritesPage extends StatefulWidget {
  const FavoritesPage({super.key, this.isRoot = false, this.isActive = true});

  final bool isRoot;
  final bool isActive;

  @override
  State<FavoritesPage> createState() => _FavoritesPageState();
}

class _FavoritesPageState extends State<FavoritesPage> {
  String? folder;
  String? _folderId;

  bool isNetwork = false;

  // 只保存常驻侧栏。临时选择器订阅自己的列表更新，关闭时随路由释放。
  FolderList? _sidebar;

  void _saveFolderSelection() {
    appdata.implicitData['favoriteFolder'] = {
      'name': folder,
      'isNetwork': isNetwork,
      if (_folderId != null) 'id': _folderId,
    };
    appdata.writeImplicitData();
  }

  void setFolder(bool isNetwork, String? folder) {
    var selectedNetwork =
        isNetwork &&
        folder != null &&
        folder.isNotEmpty &&
        folder != localAllFolderLabel;
    var selectedFolder = folder == null || folder.isEmpty
        ? localAllFolderLabel
        : folder;
    if (selectedNetwork &&
        getEnabledNetworkFavoriteData(selectedFolder) == null) {
      selectedNetwork = false;
      selectedFolder = localAllFolderLabel;
    } else if (!selectedNetwork &&
        selectedFolder != localAllFolderLabel &&
        !LocalFavoritesManager().existsFolder(selectedFolder)) {
      selectedFolder = localAllFolderLabel;
    }
    setState(() {
      this.isNetwork = selectedNetwork;
      this.folder = selectedFolder;
      _folderId = selectedNetwork || selectedFolder == localAllFolderLabel
          ? null
          : LocalFavoritesManager().getFolderId(selectedFolder);
    });
    _sidebar?.update();
    _saveFolderSelection();
  }

  void _restoreFolderSelection() {
    final data = appdata.implicitData['favoriteFolder'];
    if (data is Map) {
      final storedFolder = data['name'];
      final storedId = data['id'];
      final storedIsNetwork = data['isNetwork'] == true;
      if (!storedIsNetwork && storedId is String) {
        final resolved = LocalFavoritesManager().getFolderNameById(storedId);
        if (resolved != null) {
          folder = resolved;
          _folderId = storedId;
          return;
        }
      }
      if (storedFolder is String && storedFolder.isNotEmpty) {
        if (storedFolder == localAllFolderLabel) {
          folder = localAllFolderLabel;
          isNetwork = false;
          return;
        }
        if (storedIsNetwork) {
          if (getEnabledNetworkFavoriteData(storedFolder) != null) {
            folder = storedFolder;
            isNetwork = true;
            return;
          }
        } else if (storedId is! String) {
          final id = LocalFavoritesManager().getFolderId(storedFolder);
          if (id != null) {
            folder = LocalFavoritesManager().getFolderNameById(id);
            _folderId = id;
            return;
          }
        }
      }
    }
    folder = localAllFolderLabel;
    isNetwork = false;
    _saveFolderSelection();
  }

  void _refreshSelectedFolder() {
    final id = _folderId;
    if (id == null || !mounted) return;
    final currentName = LocalFavoritesManager().getFolderNameById(id);
    if (currentName != folder) setFolder(false, currentName);
  }

  void _onSettingsChanged() {
    final selectedFolder = folder;
    if (mounted &&
        isNetwork &&
        selectedFolder != null &&
        getEnabledNetworkFavoriteData(selectedFolder) == null) {
      setFolder(false, localAllFolderLabel);
    }
  }

  void _fallbackToAllAfterBuild() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final currentFolder = folder;
      final isInvalid =
          currentFolder == null ||
          (isNetwork
              ? getEnabledNetworkFavoriteData(currentFolder) == null
              : currentFolder != localAllFolderLabel &&
                    !LocalFavoritesManager().existsFolder(currentFolder));
      if (isInvalid) {
        setFolder(false, localAllFolderLabel);
      }
    });
  }

  Widget _buildLocalPage(String folder) {
    return LocalFavoritesPage(
      folder: folder,
      key: PageStorageKey("local_$folder"),
      showFolders: showFolderSelector,
      onFolderSelected: setFolder,
      updateFolderList: () {
        _sidebar?.updateFolders();
      },
      isActive: widget.isActive,
    );
  }

  @override
  void initState() {
    super.initState();
    _restoreFolderSelection();
    appdata.settings.addListener(_onSettingsChanged);
    LocalFavoritesManager().addListener(_refreshSelectedFolder);
  }

  @override
  void dispose() {
    appdata.settings.removeListener(_onSettingsChanged);
    LocalFavoritesManager().removeListener(_refreshSelectedFolder);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final narrow = context.width <= favoritesTwoPanelChangeWidth;
    final modern = context.modernTheme != null;
    return Stack(
      children: [
        AnimatedPositioned(
          left: narrow ? -_kLeftBarWidth : 0,
          top: 0,
          bottom: 0,
          duration: modern
              ? AnimationPolicy.durationOf(context, ModernTheme.switchPage)
              : const Duration(milliseconds: 200),
          curve: modern ? ModernTheme.ease : Curves.linear,
          child: ExcludeFocus(
            excluding: narrow,
            child: FavoritesFolderSidebar(
              selectedFolder: folder,
              isNetworkSelected: isNetwork,
              onFolderSelected: setFolder,
              onFolderListReady: (list) {
                _sidebar = list;
              },
            ).fixWidth(_kLeftBarWidth),
          ),
        ),
        Positioned(
          top: 0,
          left: narrow ? 0 : _kLeftBarWidth,
          right: 0,
          bottom: 0,
          child: buildBody(),
        ),
      ],
    );
  }

  void showFolderSelector() {
    Widget selector(BuildContext panel, [ScrollController? scroll]) =>
        FavoritesFolderSidebar(
          withAppbar: true,
          controller: scroll,
          selectedFolder: folder,
          isNetworkSelected: isNetwork,
          onFolderSelected: (network, name) {
            if (mounted) setFolder(network, name);
          },
          onSelected: () {
            if (ModalRoute.of(panel)?.isCurrent == true) panel.pop();
          },
        );

    if (context.modernTheme != null) {
      showAdaptivePanel<void>(
        context,
        useRootNavigator: true,
        builder: selector,
      );
      return;
    }
    Navigator.of(App.rootContext).push(
      PageRouteBuilder(
        barrierDismissible: true,
        fullscreenDialog: true,
        opaque: false,
        barrierColor: Colors.black.toOpacity(0.36),
        pageBuilder: (context, animation, secondary) {
          return Align(
            alignment: Alignment.centerLeft,
            child: Material(
              child: SizedBox(
                width: min(300, context.width - 16),
                child: selector(context),
              ),
            ),
          );
        },
        transitionsBuilder: (context, animation, secondary, child) {
          var offset = Tween<Offset>(
            begin: const Offset(-1, 0),
            end: const Offset(0, 0),
          );
          return SlideTransition(
            position: offset.animate(
              CurvedAnimation(parent: animation, curve: Curves.fastOutSlowIn),
            ),
            child: child,
          );
        },
      ),
    );
  }

  Widget buildBody() {
    final selectedFolder = folder;
    if (selectedFolder == null) {
      _fallbackToAllAfterBuild();
      return _buildLocalPage(localAllFolderLabel);
    }
    if (!isNetwork) {
      if (selectedFolder != localAllFolderLabel &&
          !LocalFavoritesManager().existsFolder(selectedFolder)) {
        _fallbackToAllAfterBuild();
        return _buildLocalPage(localAllFolderLabel);
      }
      return _buildLocalPage(selectedFolder);
    }
    final favoriteData = getEnabledNetworkFavoriteData(selectedFolder);
    if (favoriteData == null) {
      _fallbackToAllAfterBuild();
      return _buildLocalPage(localAllFolderLabel);
    }
    return NetworkFavoritePage(
      favoriteData,
      key: PageStorageKey("network_$selectedFolder"),
      showFolders: showFolderSelector,
    );
  }
}
