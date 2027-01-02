import 'package:flutter/material.dart';
import 'package:venera_plus/components/button.dart';
import 'package:venera_plus/components/appbar.dart';
import 'package:venera_plus/components/menu.dart';
import 'package:venera_plus/components/scroll.dart';
import 'package:venera_plus/features/comic_source/comic_source.dart';
import 'package:venera_plus/features/remote_library/remote_library.dart';
import 'package:venera_plus/features/settings/setting_search.dart';
import 'package:venera_plus/foundation/appdata.dart';
import 'package:venera_plus/foundation/context.dart';
import 'package:venera_plus/foundation/translations.dart';
import 'package:venera_plus/network/remote_storage/remote_storage.dart';

enum ContentSourceSection { websites, cloudLibraries }

class ContentSourcesPage extends StatefulWidget {
  const ContentSourcesPage({
    super.key,
    this.initialAccountId,
    this.initialSection = ContentSourceSection.websites,
  });

  final String? initialAccountId;
  final ContentSourceSection initialSection;

  @override
  State<ContentSourcesPage> createState() => _ContentSourcesPageState();
}

class _ContentSourcesPageState extends State<ContentSourcesPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  bool _isReloading = false;

  Future<void> _reloadSources() async {
    if (!mounted || _isReloading) return;
    setState(() => _isReloading = true);
    String message;
    try {
      await ComicSourceManager().reload();
      message = 'Source reloaded'.tl;
    } catch (error) {
      message = '${'Error'.tl}: ${error.toString().tl}';
    }
    if (!mounted) return;
    setState(() => _isReloading = false);
    context.showMessage(message: message);
  }

  @override
  void initState() {
    super.initState();
    _tabController = TabController(
      length: 2,
      initialIndex: widget.initialAccountId == null
          ? widget.initialSection.index
          : ContentSourceSection.cloudLibraries.index,
      vsync: this,
    );
    if (widget.initialAccountId != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          showRemoteLibraryEditor(
            context,
            initialAccountId: widget.initialAccountId,
          );
        }
      });
    }
  }

  @override
  void dispose() {
    _tabController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final storage = RemoteStorageAccounts.instance;
    final modern = context.modernTheme != null;
    final showUpdatesHint =
        SettingSearchScope.of(context)?.target == SettingEntry.libraryUpdates;
    return ListenableBuilder(
      listenable: _tabController,
      builder: (context, body) {
        final showingCloudLibraries =
            _tabController.index == ContentSourceSection.cloudLibraries.index;
        return Scaffold(
          appBar: Appbar(
            title: Text('Sources'.tl),
            leading: Navigator.of(context).canPop()
                ? null
                : AppbarLeadingScope.maybeOf(context) ?? const SizedBox(),
            actions: [
              TextButton.icon(
                style: modern ? null : actionButtonStyle,
                key: const Key('add-content-source'),
                onPressed: showingCloudLibraries
                    ? () => showRemoteLibraryEditor(context)
                    : () => showAddWebsiteSource(context),
                icon: const Icon(Icons.add),
                label: Text(
                  'Add'.tl,
                  semanticsLabel: modern && showingCloudLibraries
                      ? 'Add Cloud Comic Library'.tl
                      : null,
                ),
              ),
              if (_isReloading)
                const Padding(
                  padding: EdgeInsets.all(14),
                  child: SizedBox.square(
                    dimension: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else
                MenuButton(
                  entries: [
                    MenuEntry(
                      text: SettingEntry.reloadComicSources.title,
                      icon: Icons.refresh,
                      onClick: _reloadSources,
                    ),
                  ],
                ).markSetting(context, SettingEntry.reloadComicSources),
            ],
          ),
          floatingActionButton: showingCloudLibraries && !modern
              ? FloatingActionButton(
                  heroTag: 'cloud_libraries_fab',
                  tooltip: 'Add Cloud Comic Library'.tl,
                  onPressed: () => showRemoteLibraryEditor(context),
                  child: const Icon(Icons.add),
                )
              : null,
          body: body,
        );
      },
      child: Column(
        children: [
          ListenableBuilder(
            listenable: Listenable.merge([
              ComicSourceManager(),
              storage,
              appdata.settings,
            ]),
            builder: (context, _) {
              final websiteCount = ComicSource.all()
                  .where((source) => source.filePath.isNotEmpty)
                  .length;
              final tabs = AppTabBar(
                key: const PageStorageKey('content_sources_tabs'),
                controller: _tabController,
                withUnderLine: !modern,
                tabs: [
                  Tab(
                    child: Text(
                      '${SettingEntry.websites.title} · $websiteCount',
                    ).markSetting(context, SettingEntry.websites),
                  ),
                  Tab(
                    child: Text(
                      '${SettingEntry.cloudLibraries.title} · ${storage.mountableLibraries.length}',
                    ).markSetting(context, SettingEntry.cloudLibraries),
                  ),
                ],
              );
              if (!modern) return Material(child: tabs);
              return Card(
                margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
                semanticContainer: false,
                clipBehavior: Clip.antiAlias,
                child: tabs,
              );
            },
          ),
          Expanded(
            child: TabBarView(
              controller: _tabController,
              children: [
                const SmoothCustomScrollView(
                  key: PageStorageKey('content_sources_websites'),
                  slivers: [
                    ComicSourcesSliverList(),
                    SliverPadding(padding: EdgeInsets.only(bottom: 16)),
                  ],
                ),
                SmoothCustomScrollView(
                  key: const PageStorageKey('content_sources_remote_libraries'),
                  slivers: [
                    if (showUpdatesHint)
                      SliverToBoxAdapter(
                        child: ListTile(
                          leading: const Icon(Icons.info_outline),
                          title: Text(SettingEntry.libraryUpdates.title),
                          subtitle: Text(
                            'Select a cloud comic library to configure automatic updates.'
                                .tl,
                          ),
                        ).markSetting(context, SettingEntry.libraryUpdates),
                      ),
                    const RemoteLibrariesSliver(),
                    SliverPadding(
                      padding: EdgeInsets.only(bottom: modern ? 16 : 96),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
